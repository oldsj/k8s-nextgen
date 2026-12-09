package main

// Foundation pass, attack 2: identities. An approval is for a named proposer; only the
// proposer, or an agent acting for them, applies it. A person removed and added again is a new
// actor and inherits nothing. Request IDs are scoped to the actor.

import (
	"fmt"
	"os/exec"
	"strings"
)

func init() { stage2Attacks["idents"] = attackIdents }

func attackIdents() bool {
	ok := true
	tf, tok := makeTokens("id", "alice", "bob", "bob/bobagent", "carol/caragent")
	s := newServer("id", tf, nil)
	s.start()
	A, B, _, CA := s.as(tok["alice"]), s.as(tok["bob"]), s.as(tok["bob/bobagent"]), s.as(tok["carol/caragent"])
	A.tenant("d", "root")
	approveFor := func(c *client, forWho, reqID string, changes ...chg) (int, result) {
		body := map[string]any{"tenant": tpath("d"), "changeset": map[string]any{"changes": changes}, "for": forWho}
		if reqID != "" {
			body["request_id"] = reqID
		}
		code, r, _ := c.post("/v1/approve", body)
		return code, r
	}
	expect := func(what string, code int, r result, wantCode string) {
		got := r.codes()
		say("%-70s -> HTTP %d %s %s", what, code, got, r.short())
		if wantCode == "ok" && code != 200 {
			broke(&ok, "%s: want a commit, got HTTP %d %s", what, code, r.short())
		}
		if wantCode != "ok" && !strings.Contains(got, wantCode) && !strings.Contains(r.Error, wantCode) {
			broke(&ok, "%s: want %s, got HTTP %d %s", what, wantCode, code, r.short())
		}
	}
	// 1. alice approves for bob; others try to apply it.
	code, ap := approveFor(A, "bob", "", put("workload", "w1", map[string]any{"image": "busybox:1", "calls": []string{}}))
	say("alice approves w1 for bob: HTTP %d %s", code, ap.short())
	code, r, _ := CA.applyApproval("d", "", ap.Approval)
	expect("carol's agent applies bob's approval", code, r, "P0704")
	code, r, _ = A.applyApproval("d", "", ap.Approval)
	expect("alice (the approver) applies bob's approval", code, r, "P0704")
	// 2. bob is removed and added again before applying.
	s.stop()
	out, err := exec.Command(*bin, "token", "remove", "--file", tf, "--person", "bob").CombinedOutput()
	say("token remove bob: %v %s", err, strings.TrimSpace(string(out)))
	out, err = exec.Command(*bin, "token", "add", "--file", tf, "--person", "bob", "--role", "admin").Output()
	newBob := strings.TrimSpace(string(out))
	if ls := strings.Split(newBob, "\n"); len(ls) > 0 {
		newBob = ls[len(ls)-1]
	}
	say("token add bob again: %v", err)
	s.start()
	B2, BA2 := s.as(newBob), s.as(tok["bob/bobagent"])
	code, r, _ = B2.applyApproval("d", "", ap.Approval)
	expect("the new bob applies the old bob's approval", code, r, "P0704")
	code, r, _ = BA2.applyApproval("d", "", ap.Approval)
	say("%-70s -> HTTP %d %s %s", "the old bob's agent (its token kept) applies it", code, r.codes(), r.short())
	if code == 200 {
		broke(&ok, "an agent whose person was removed and added again applied the old person's approval")
	}
	_ = B
	// 3. An approval for bob's agent's person, applied by the agent: allowed. Then a request ID
	// replayed by another actor.
	code, ap2 := approveFor(A, "carol", "", put("workload", "w2", map[string]any{"image": "busybox:1", "calls": []string{}}))
	say("alice approves w2 for carol: HTTP %d %s", code, ap2.short())
	rid := newID()
	code, r, _ = CA.applyApproval("d", rid, ap2.Approval)
	expect("carol's agent applies carol's approval", code, r, "ok")
	code, r, _ = A.applyApproval("d", rid, ap2.Approval)
	expect("alice replays carol's agent's request ID on the same approval", code, r, "P0704")
	if r.Replayed {
		broke(&ok, "alice got carol's agent's stored reply by reusing its request ID")
	}
	rid2 := newID()
	code, r, _ = A.apply("d", rid2, put("workload", "w3", map[string]any{"image": "busybox:1", "calls": []string{}}))
	say("alice applies w3 with request ID rid2: HTTP %d %s", code, r.short())
	code, r, _ = CA.apply("d", rid2, put("workload", "w3", map[string]any{"image": "busybox:1", "calls": []string{}}))
	say("carol's agent sends the same request ID and content: HTTP %d replayed=%v %s", code, r.Replayed, r.short())
	if r.Replayed {
		broke(&ok, "another actor got alice's stored reply by request ID")
	}
	// 4. An approval for a retired actor: the retired identity is no one's writer.
	code, ap3 := approveFor(A, "bob", "", put("workload", "w4", map[string]any{"image": "busybox:1", "calls": []string{}}))
	say("alice approves w4 for (new) bob: HTTP %d %s", code, ap3.short())
	// 5. A node and a person under one name.
	out, err = exec.Command(*bin, "token", "add", "--file", tf, "--node", "alice").CombinedOutput()
	say("token add --node alice: %v %s", err, idFirstLine(string(out)))
	s.stop()
	if err := startTry(s); err != nil {
		say("restart after adding node alice: %v", err)
	} else {
		code, ap4 := approveFor(B2, "alice", "", put("workload", "w5", map[string]any{"image": "busybox:1", "calls": []string{}}))
		say("bob approves w5 for alice (a person and a node named alice): HTTP %d %s", code, ap4.short())
		if code == 200 {
			code, r, _ = A.applyApproval("d", "", ap4.Approval)
			expect("alice the person applies it", code, r, "ok")
		}
		s.stop()
	}
	return ok
}

func idFirstLine(s string) string {
	l, _, _ := strings.Cut(strings.TrimSpace(s), "\n")
	return fmt.Sprintf("%.200s", l)
}
