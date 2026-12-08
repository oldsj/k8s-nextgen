import sys, time; sys.path.insert(0, __import__("os").path.dirname(__file__)); from vlib import *
ok, s = reset("rw"); print(ok); print(sanitize(s))
r = Run("smoke-1", "rw"); r.snap("before"); r.writer(1, P_START); time.sleep(6); r.stop_writers(); r.wait_synced(); r.collect(); print(r.verify())
