package agent

// The order of a replacement (handover.go), with a fake puller and a fake old instance: the new
// image is pulled and unpacked before the old instance is asked to stop, and the replacement
// goes on only once the old one has ended, whether the pull worked or not. It covers the order
// inside prepareThenReplace only: the agent's assign, its lock, its reports and a real pull are
// scripts/one-application.sh's steps U.3 and U.4 on a real node.

import (
	"errors"
	"reflect"
	"sync"
	"testing"
	"time"
)

// tOld is the running instance a replacement replaces: asked to stop, it ends a little later.
type tOld struct {
	log    *[]string
	stopc  chan struct{}
	done   chan struct{}
	answer func() bool // whether it still answers
}

func newTOld(log *[]string, mu *sync.Mutex) *tOld {
	o := &tOld{log: log, stopc: make(chan struct{}), done: make(chan struct{})}
	go func() {
		<-o.stopc
		time.Sleep(20 * time.Millisecond) // its stop grace
		mu.Lock()
		*o.log = append(*o.log, "old ended")
		mu.Unlock()
		close(o.done)
	}()
	o.answer = func() bool {
		select {
		case <-o.stopc:
			return false
		default:
			return true
		}
	}
	return o
}

func TestPrepareThenReplace(t *testing.T) {
	for _, c := range []struct {
		name    string
		pullErr error
		stopped bool
		want    []string
	}{
		{"pulled", nil, false, []string{"pull while the old one answers", "unpack while the old one answers", "stop old", "old ended", "returned"}},
		{"pull fails", errors.New("manifest unknown"), false, []string{"pull while the old one answers", "stop old", "old ended", "returned"}},
		// Told to stop while it pulled: it asks nothing to stop itself (the set that left the
		// instance out asked the old one), and its end still waits for the old one's.
		{"told to stop", nil, true, []string{"pull while the old one answers", "unpack while the old one answers", "old ended", "returned"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			var mu sync.Mutex
			var log []string
			note := func(s string) { mu.Lock(); log = append(log, s); mu.Unlock() }
			old := newTOld(&log, &mu)
			// The fake puller: each step notes whether the old instance answered while it ran.
			step := func(what string) {
				time.Sleep(10 * time.Millisecond)
				if old.answer() {
					note(what + " while the old one answers")
				} else {
					note(what + " after the old one was asked to stop")
				}
			}
			prepare := func() error {
				step("pull")
				if c.pullErr != nil {
					return c.pullErr
				}
				step("unpack")
				return nil
			}
			handOver := func(error) ([]<-chan struct{}, bool) {
				if c.stopped {
					close(old.stopc) // as the set that left the instance out did, not this execution
					return []<-chan struct{}{old.done}, true
				}
				note("stop old")
				close(old.stopc)
				return []<-chan struct{}{old.done}, false
			}
			stopped, err := prepareThenReplace(prepare, handOver)
			note("returned")
			if !errors.Is(err, c.pullErr) || stopped != c.stopped {
				t.Fatalf("got stopped %v, error %v; want %v, %v", stopped, err, c.stopped, c.pullErr)
			}
			mu.Lock()
			defer mu.Unlock()
			if !reflect.DeepEqual(log, c.want) {
				t.Fatalf("order:\n got  %q\n want %q", log, c.want)
			}
		})
	}
}
