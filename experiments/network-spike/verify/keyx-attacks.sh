#!/bin/bash
# Key-exchange review, run against the author's agent unchanged (pair n1 -> n2).
#  1. replay: record a real exchange through an on-path proxy, then replay msg1 (and msg3) to the responder.
#  2. swallowed msg3: the proxy forwards msg1 and msg2 and drops msg3. Who installed what?
#  3. swapped published keys: (a) n2's and n3's ML-KEM/P-384 keys swapped in n1's copy;
#     (b) n2's and n3's WireGuard keys swapped in the published file on n1 and n2.
. "$(dirname "$0")/lib.sh"
for i in 1 2; do limactl copy "$VERIFY/keyx-mitm.py" "${VMS[$((i-1))]}:/tmp/keyx-mitm.py"; done
psk() { on $1 "wg show wg0 preshared-keys | grep $(wgpub $2) | cut -f2 | cut -c1-8"; }
png() { on 1 "ip netns exec i11 ping -c 10 -i 0.05 -W1 $P:1::$1 | grep -o '[0-9]* received'"; }
serve2() { on 2 "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve $1 > /tmp/keyx.log 2>&1 &"; sleep 0.5; }
serve2 "-ack"
on 1 "agent keyx run -peer n2 -q -kick ackreadd > /dev/null"; sleep 0.3
echo "start: psk n1->n2 $(psk 1 2), n2->n1 $(psk 2 1); ping i11->i21 $(png 21)"
echo "== 1. replay"
on 2 "nohup python3 /tmp/keyx-mitm.py proxy record 7001 127.0.0.1 7000 /tmp/rec.bin > /tmp/mitm.log 2>&1 &"; sleep 0.5
on 1 "agent keyx run -peer n2 -port 7001 -q -kick ackreadd | head -1"; sleep 0.5
on 2 "cat /tmp/mitm.log"
before=$(psk 2 1); echo "recorded exchange installed: psk n1->n2 $(psk 1 2), n2->n1 $before"
on 2 "python3 /tmp/keyx-mitm.py replay 127.0.0.1 7000 /tmp/rec.bin; sleep 0.5; tail -1 /tmp/keyx.log | cut -c17-"
echo "after replay: n2->n1 psk $(psk 2 1) (was $before); ping $(png 21)"
echo "== 2. msg3 swallowed (initiator uses the clean procedure: -kick ackreadd)"
on 2 "nohup python3 /tmp/keyx-mitm.py proxy drop3 7001 127.0.0.1 7000 x > /tmp/mitm.log 2>&1 &"; sleep 0.5
on 1 "agent keyx run -peer n2 -port 7001 -kick ackreadd 2>&1 | grep -E 'no installed|failed|exchanges=' | cut -c17-"
on 2 "cat /tmp/mitm.log; tail -1 /tmp/keyx.log | cut -c17-"
echo "after: psk n1->n2 $(psk 1 2), n2->n1 $(psk 2 1); ping now (old session) $(png 21)"
on 1 "wg show wg0 endpoints | grep $(wgpub 2) > /tmp/ep; wg show wg0 allowed-ips | grep $(wgpub 2) | cut -f2 | tr ' ' ',' > /tmp/aips
  K=\$(wg show wg0 preshared-keys | grep $(wgpub 2) | cut -f2); echo \$K > /tmp/k
  wg set wg0 peer $(wgpub 2) remove; wg set wg0 peer $(wgpub 2) preshared-key /tmp/k endpoint \$(cut -f2 /tmp/ep) allowed-ips \$(cat /tmp/aips)"
echo "after the next handshake (forced here; WireGuard's own comes within 120 s): ping $(png 21)"
on 1 "agent keyx run -peer n2 -q -kick ackreadd > /dev/null"; sleep 0.3; echo "a fresh exchange repairs it: ping $(png 21)"
echo "== 3a. n2's and n3's ML-KEM and P-384 keys swapped in n1's copy of the published file"
on 1 "cp /tmp/peers.json /tmp/peers.orig; python3 - <<'PY'
import json; l=json.load(open('/tmp/peers.orig')); d={p['node']:p for p in l}
for f in ('mlkem1024_ek','p384_pub'): d['n2'][f], d['n3'][f] = d['n3'][f], d['n2'][f]
json.dump(l, open('/tmp/peers.swapa','w'))
PY
agent keyx run -peer n2 -pubs /tmp/peers.swapa -kick ackreadd 2>&1 | grep -E 'failed|exchanges=' | cut -c17-"
on 2 "tail -1 /tmp/keyx.log | cut -c17-"
echo "psk n1->n2 $(psk 1 2), n2->n1 $(psk 2 1); ping $(png 21)"
echo "== 3b. n2's and n3's WireGuard keys swapped in the published file (on n1 and n2)"
for i in 1 2; do on $i "python3 - <<'PY'
import json; l=json.load(open('/tmp/peers.json')); d={p['node']:p for p in l}
d['n2']['wg'], d['n3']['wg'] = d['n3']['wg'], d['n2']['wg']
json.dump(l, open('/tmp/peers.swapb','w'))
PY"; done
on 2 "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve -ack -pubs /tmp/peers.swapb > /tmp/keyx.log 2>&1 &"; sleep 0.5
b12=$(psk 1 2) b13=$(psk 1 3) b21=$(psk 2 1)
on 1 "agent keyx run -peer n2 -pubs /tmp/peers.swapb -kick ackreadd 2>&1 | grep -E 'failed|exchanges=' | cut -c17-"
on 2 "tail -2 /tmp/keyx.log | cut -c17-"
echo "psk n1->n2 $b12 -> $(psk 1 2); n1->n3 $b13 -> $(psk 1 3); n2->n1 $b21 -> $(psk 2 1)"
echo "ping i11->i21 (n2) $(png 21); i11->i31 (n3) $(png 31)"
echo "repair:"; serve2 "-ack"; on 3 "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve -ack > /tmp/keyx.log 2>&1 &"; sleep 0.5
on 1 "agent keyx run -peer n2 -q -kick ackreadd >/dev/null; agent keyx run -peer n3 -q -kick ackreadd > /dev/null"; sleep 0.3
echo "ping i11->i21 $(png 21); i11->i31 $(png 31)"
