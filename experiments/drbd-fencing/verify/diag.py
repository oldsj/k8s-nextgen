# diag.py MODE: bisects the Lima forwarder failure. MODE cutc | snap | both. Probes VM 1's SSH every 2 s.
import sys,time; sys.path.insert(0,"."); from vlib import *
mode=sys.argv[1]; ok,s=reset("rw"); print("reset",ok)
r=Run("diag-"+mode,"rw"); r.writer(1,P_START,sleep=float(sys.argv[2]) if len(sys.argv)>2 else 0.004)
tc=time.time()+3; extra = "; "+CUTC if mode in ("cutc","both") else ""
sched(1, tc, drop_rules(1,2)+"; "+drop_rules(1,3)+extra); sched(2,tc,drop_rules(2,1)); sched(3,tc,drop_rules(3,1))
for i in range(15):
    t=time.time()
    if mode=='gap' and 1<=i<=4: time.sleep(2); continue
    if mode in ("snap","both") and i==4: o=status_text([1],"rw").replace("\n"," ")[:120]
    else: o=vm(1,"echo alive",timeout=5).strip()
    print("%.1f"%(t-tc), o[:120], flush=True); time.sleep(max(0,t+2-time.time()))
heal_all(); time.sleep(8); print("after heal:", vm(1,"echo alive",timeout=20)); r.stop_writers()
