package main

import (
	"context"
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// sim drives the real fairq.Queue one turn at a time, so turn order is exact.
type sim struct {
	q      *fairq.Queue
	grants chan simGrant
	cur    *fairq.Turn
	waits  int
}

type simGrant struct {
	label string
	key   fairq.Key
	t     *fairq.Turn
}

func newSim() *sim {
	s := &sim{q: fairq.New(fairq.Options{}), grants: make(chan simGrant, 100000)}
	t, _ := s.q.Wait(context.Background(), fairq.Key{Actor: "start"})
	s.cur = t
	return s
}

func (s *sim) waiting() int {
	n := 0
	for _, w := range s.q.Stats().Waiting {
		n += w
	}
	return n
}

// enqueue sends one request; it returns false if it was refused over its share.
func (s *sim) enqueue(k fairq.Key, label string) bool {
	before := s.waiting()
	errc := make(chan error, 1)
	go func() {
		t, err := s.q.Wait(context.Background(), k)
		if err != nil {
			errc <- err
			return
		}
		s.grants <- simGrant{label, k, t}
	}()
	for {
		select {
		case <-errc:
			return false
		default:
		}
		if s.waiting() > before {
			return true
		}
		time.Sleep(20 * time.Microsecond)
	}
}

// next ends the turn out and returns who got the next one.
func (s *sim) next() simGrant {
	s.cur.End()
	g := <-s.grants
	s.cur = g.t
	return g
}

func attackFairSim() bool {
	ok := true
	T := func() ident.ID { return ident.New() }

	// S1: three tenants; tenant L has 64 writers in 8 actors (each actor keeps 4 waiting, the
	// rest are refused and retry). A newcomer arrives in A, then one in A and one in B together.
	{
		s := newSim()
		L, A, B := T(), T(), T()
		refill := func(actor string) {
			for s.enqueue(fairq.Key{Tenant: L, Actor: actor}, "L/"+actor) {
			}
		}
		for a := 0; a < 8; a++ {
			refill(fmt.Sprintf("l%d", a))
		}
		run := func(n int) {
			for i := 0; i < n; i++ {
				g := s.next()
				if g.key.Tenant == L {
					refill(g.key.Actor)
				}
			}
		}
		run(37)
		s.enqueue(fairq.Key{Tenant: A, Actor: "a"}, "A")
		turns := 0
		for {
			turns++
			g := s.next()
			if g.label == "A" {
				break
			}
			refill(g.key.Actor)
		}
		say("S1  64 runaway writers in 8 actors of tenant L: a newcomer in A got the %s turn after it arrived (the turn in service, then its own = 2)", ord(turns+1))
		if turns+1 > 2 {
			broke(&ok, "S1: a newcomer in another tenant waited %d turns", turns+1)
		}
		run(13)
		s.enqueue(fairq.Key{Tenant: A, Actor: "a"}, "A")
		s.enqueue(fairq.Key{Tenant: B, Actor: "b"}, "B")
		got := map[string]int{}
		for turns = 1; len(got) < 2; turns++ {
			g := s.next()
			if g.label == "A" || g.label == "B" {
				got[g.label] = turns + 1
				continue
			}
			refill(g.key.Actor)
		}
		say("S1  newcomers in A and B together: A served at turn %d, B at turn %d (counting the turn in service as 1)", got["A"], got["B"])
		if got["A"] > 3 || got["B"] > 3 {
			broke(&ok, "S1: newcomers in A and B waited %d and %d turns", got["A"], got["B"])
		}
	}

	// S2: a newcomer actor inside the runaway's own tenant L, while A and B also keep writing.
	{
		s := newSim()
		L, A, B := T(), T(), T()
		refill := func(k fairq.Key) {
			for s.enqueue(k, k.Actor) {
			}
		}
		for a := 0; a < 8; a++ {
			refill(fairq.Key{Tenant: L, Actor: fmt.Sprintf("l%d", a)})
		}
		refill(fairq.Key{Tenant: A, Actor: "a"})
		refill(fairq.Key{Tenant: B, Actor: "b"})
		for i := 0; i < 20; i++ {
			refill(s.next().key)
		}
		worst := 0
		for trial := 0; trial < 6; trial++ {
			s.enqueue(fairq.Key{Tenant: L, Actor: "n"}, "n")
			turns := 1
			for {
				g := s.next()
				turns++
				if g.label == "n" {
					break
				}
				refill(g.key)
			}
			worst = max(worst, turns)
			for i := 0; i < 1+trial; i++ {
				refill(s.next().key)
			}
		}
		say("S2  a newcomer actor in L, with A and B also writing: served by turn %d at worst over 6 trials (the bound claims 2)", worst)
		if worst > 2 {
			broke(&ok, "S2: a newcomer actor in an active tenant waited up to %d turns while other tenants were active (the plan's bound is 2)", worst)
		}
	}

	// S2b (added by the builder after verification): as S2, but each trial's newcomer is a new
	// actor, never served. S2 reuses actor n, which after its first trial has been served more
	// recently than L's eight runaway actors and so waits for a round of them. Under the
	// least-recently-served queue a never-served actor goes at its tenant's next turn, once
	// every earlier arrival has had one (hence 40 turns of warm-up, not 20): the
	// turn in service, at most one turn of each other active tenant, then its own (4 here).
	{
		s := newSim()
		L, A, B := T(), T(), T()
		refill := func(k fairq.Key) {
			for s.enqueue(k, k.Actor) {
			}
		}
		for a := 0; a < 8; a++ {
			refill(fairq.Key{Tenant: L, Actor: fmt.Sprintf("l%d", a)})
		}
		refill(fairq.Key{Tenant: A, Actor: "a"})
		refill(fairq.Key{Tenant: B, Actor: "b"})
		for i := 0; i < 40; i++ { // long enough that every runaway actor has had a turn
			refill(s.next().key)
		}
		worst := 0
		for trial := 0; trial < 6; trial++ {
			name := fmt.Sprintf("n%d", trial)
			s.enqueue(fairq.Key{Tenant: L, Actor: name}, name)
			turns := 1
			for {
				g := s.next()
				turns++
				if g.label == name {
					break
				}
				refill(g.key)
			}
			worst = max(worst, turns)
			for i := 0; i < 1+trial; i++ {
				refill(s.next().key)
			}
		}
		say("S2b a new actor in L each trial, with A and B also writing: served by turn %d at worst over 6 trials (bound: 1 + 2 other tenants + its own = 4)", worst)
		if worst > 4 {
			broke(&ok, "S2b: a never-served actor in an active tenant waited %d turns with 3 tenants active (bound 4)", worst)
		}
	}

	// S3: a runaway with only two writers in a closed loop: each sends its next write as soon
	// as its last one ends, so one arrives during each of the runaway's own turns, when the
	// runaway has nothing waiting. A newcomer in another tenant arrives once.
	for _, sameTenant := range []bool{false, true} {
		s := newSim()
		R, H := T(), T()
		if sameTenant {
			H = R
		}
		rk := fairq.Key{Tenant: R, Actor: "r"}
		s.enqueue(rk, "r")
		s.next() // r's first write is in its turn
		s.enqueue(fairq.Key{Tenant: H, Actor: "h"}, "h")
		turns, served := 1, false
		for ; turns < 10000; turns++ {
			s.enqueue(rk, "r") // the other writer's next write arrives during r's turn
			g := s.next()
			if g.label == "h" {
				served = true
				break
			}
		}
		where := "another tenant"
		if sameTenant {
			where = "the same tenant (another actor)"
		}
		if served {
			say("S3  closed-loop runaway with 2 writers; newcomer in %s served at turn %d", where, turns+1)
		} else {
			say("S3  closed-loop runaway with 2 writers; newcomer in %s NOT served in %d turns", where, turns)
			broke(&ok, "S3: a runaway with two closed-loop writers starves a newcomer in %s: each of its writes arrives while it has nothing waiting, joins the ring right after the turn in service, and so goes ahead of the newcomer", where)
		}
	}

	// S4: what more tenants buy a writer. One honest tenant and a writer spread over n tenants,
	// every one of them keeping 4 waiting.
	for _, n := range []int{1, 2, 4, 8} {
		s := newSim()
		hon := fairq.Key{Tenant: T(), Actor: "h"}
		var run []fairq.Key
		for i := 0; i < n; i++ {
			run = append(run, fairq.Key{Tenant: T(), Actor: "r"})
		}
		refill := func(k fairq.Key) {
			for s.enqueue(k, k.Actor) {
			}
		}
		refill(hon)
		for _, k := range run {
			refill(k)
		}
		h := 0
		for i := 0; i < 900; i++ {
			g := s.next()
			if g.key == hon {
				h++
			}
			refill(g.key)
		}
		say("S4  a writer in %d tenants against one honest tenant: the honest tenant got %.0f%% of 900 turns", n, 100*float64(h)/900)
	}
	return ok
}

func ord(n int) string {
	switch n {
	case 1:
		return "1st"
	case 2:
		return "2nd"
	case 3:
		return "3rd"
	}
	return fmt.Sprintf("%dth", n)
}
