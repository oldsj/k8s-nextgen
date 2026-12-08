// wake-nfq: packets matching the nft rule go to queue 0. While asleep, the first
// queued packet runs -restore once; queued packets are held until the restore
// returns and the listener exists, then all are accepted. Awake: accept at once.
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	nfqueue "github.com/florianl/go-nfqueue/v2"
	"github.com/mdlayher/netlink"
)

func main() {
	restore := flag.String("restore", "/work/restore.sh", "")
	ns := flag.String("netns", "sb1", "")
	flag.Parse()
	nf, err := nfqueue.Open(&nfqueue.Config{NfQueue: 0, MaxPacketLen: 128, MaxQueueLen: 1024,
		Copymode: nfqueue.NfQnlCopyPacket, WriteTimeout: 50 * time.Millisecond})
	if err != nil {
		log.Fatal(err)
	}
	defer nf.Close()
	_ = nf.SetOption(netlink.NoENOBUFS, true)
	var mu sync.Mutex
	var held []uint32
	waking := false
	listening := func() bool {
		out, _ := exec.Command("ip", "netns", "exec", *ns, "ss", "-Hltn", "sport = :5432").Output()
		return strings.Contains(string(out), "LISTEN")
	}
	fn := func(a nfqueue.Attribute) int {
		id := *a.PacketID
		mu.Lock()
		defer mu.Unlock()
		if _, err := os.Stat("/work/asleep"); err != nil && !waking {
			nf.SetVerdict(id, nfqueue.NfAccept)
			return 0
		}
		held = append(held, id)
		if !waking {
			waking = true
			go func() {
				t := time.Now()
				out, err := exec.Command(*restore).CombinedOutput()
				for i := 0; i < 3000 && !listening(); i++ {
					time.Sleep(5 * time.Millisecond)
				}
				mu.Lock()
				log.Printf("restore+listen took %v err=%v held=%d %s", time.Since(t), err, len(held), out)
				for _, h := range held {
					nf.SetVerdict(h, nfqueue.NfAccept)
				}
				held = nil
				waking = false
				mu.Unlock()
			}()
		}
		return 0
	}
	if err := nf.RegisterWithErrorFunc(context.Background(), fn, func(e error) int {
		log.Printf("nfqueue error: %v", e)
		return 0
	}); err != nil {
		log.Fatal(err)
	}
	select {}
}
