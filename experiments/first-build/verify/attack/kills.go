package main

import (
	"fmt"
	"math/rand"
	"os"
	"strconv"
	"sync"
	"time"
)

// attackKills: SIGKILL the server at random moments under concurrent load with request IDs,
// restart it, and retry every request whose reply was lost with the same ID (ADR 0027).
func attackKills() bool {
	ok := true
	kills := 30
	if v, err := strconv.Atoi(os.Getenv("KILLS")); err == nil {
		kills = v
	}
	tf, tok := makeTokens("kills", "owner", "second", "owner/agent-a")
	s := newServer("kills", tf, nil)
	s.start()
	o := s.as(tok["owner"])
	for w := 0; w < 8; w++ {
		o.tenant(fmt.Sprintf("ex%d", w), "root")
	}
	actors := []string{"owner", "second", "owner/agent-a"}

	type req struct {
		id, a, b string
		actor    string
		tenant   string
		lost     int // attempts that got no reply
		final    result
	}
	var mu sync.Mutex
	var reqs []*req
	stop := make(chan struct{})
	var wg sync.WaitGroup
	var srvMu sync.RWMutex // held for writing while the server restarts
	for w := 0; w < 8; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			actor := actors[w%len(actors)]
			for i := 0; i < 450; i++ {
				select {
				case <-stop:
					return
				default:
				}
				r := &req{id: newID(), a: fmt.Sprintf("a-%d-%d", w, i), b: fmt.Sprintf("b-%d-%d", w, i), actor: actor, tenant: fmt.Sprintf("ex%d", w)}
				for {
					srvMu.RLock()
					c := s.as(tok[actor])
					srvMu.RUnlock()
					code, res, err := c.apply(r.tenant, r.id, wl(r.a), wl(r.b, r.a))
					if err == nil && code == 200 {
						r.final = res
						break
					}
					if err == nil && code == 429 {
						time.Sleep(20 * time.Millisecond)
						continue
					}
					if err == nil && code != 500 && code != 503 {
						mu.Lock()
						broke(&ok, "request %s: HTTP %d %s", r.id, code, res.short())
						mu.Unlock()
						break
					}
					r.lost++
					time.Sleep(time.Duration(20+rand.Intn(80)) * time.Millisecond)
				}
				mu.Lock()
				reqs = append(reqs, r)
				mu.Unlock()
				time.Sleep(25 * time.Millisecond)
			}
		}(w)
	}
	for k := 0; k < kills; k++ {
		time.Sleep(time.Duration(150+rand.Intn(900)) * time.Millisecond)
		srvMu.Lock()
		s.kill9()
		s.start()
		srvMu.Unlock()
	}
	time.Sleep(time.Second)
	close(stop)
	wg.Wait()
	say("%d kills; %d requests from 8 writers in 3 actors", kills, len(reqs))

	o = s.as(tok["owner"])
	byReq := map[string]csRec{}
	objs := map[string]object{}
	for w := 0; w < 8; w++ {
		t := fmt.Sprintf("ex%d", w)
		for _, c := range o.changesets(t) {
			if c.RequestID == "" {
				continue
			}
			if _, dup := byReq[c.Actor+"/"+c.RequestID]; dup {
				broke(&ok, "request %s has two changesets", c.RequestID)
			}
			byReq[c.Actor+"/"+c.RequestID] = c
		}
		for _, x := range o.list(t, "workload") {
			if _, dup := objs[x.Name]; dup {
				broke(&ok, "workload %s is there twice", x.Name)
			}
			objs[x.Name] = x
		}
	}
	actorName := map[string]string{"owner": "owner", "second": "second", "owner/agent-a": "owner via agent-a"}
	lostN, replayedAfterLoss, committedAfterLoss := 0, 0, 0
	for _, r := range reqs {
		c, found := byReq[actorName[r.actor]+"/"+r.id]
		if !found {
			broke(&ok, "request %s (%s) has no changeset", r.id, r.actor)
			continue
		}
		if c.ID != r.final.Changeset {
			broke(&ok, "request %s: reply names changeset %s, store has %s", r.id, r.final.Changeset, c.ID)
		}
		if c.Outcomes != 2 {
			broke(&ok, "request %s: %d outcomes", r.id, c.Outcomes)
		}
		for _, ob := range r.final.Objects {
			if objs[ob.Name].ID != ob.ID {
				broke(&ok, "request %s: reply gives %s identity %s, store has %s", r.id, ob.Name, ob.ID, objs[ob.Name].ID)
			}
		}
		if r.lost > 0 {
			lostN++
			if r.final.Replayed {
				replayedAfterLoss++
			} else {
				committedAfterLoss++
			}
		} else if r.final.Replayed {
			broke(&ok, "request %s was replayed on its first attempt", r.id)
		}
	}
	if len(objs) > 0 && len(objs) != 2*len(reqs) {
		// Every object belongs to one request.
		broke(&ok, "%d workloads for %d requests of 2", len(objs), len(reqs))
	}
	say("objects %d; changesets with a request ID %d", len(objs), len(byReq))
	say("requests whose reply was lost at least once: %d; the retry replayed %d, committed %d", lostN, replayedAfterLoss, committedAfterLoss)
	invariants(&ok, o, "after the kills")
	s.stop()
	return ok
}
