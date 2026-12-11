# x4zc: an mDNS exchange with python-zeroconf, the mDNS library Home Assistant uses, held to one
# interface address, as Home Assistant's network settings hold it to the adapters chosen there.
#
#   python3 x4zc.py register ADDR NAME SECONDS   announce NAME._x4hub._tcp.local. at ADDR:8123
#   python3 x4zc.py browse ADDR SECONDS          print each _x4hub._tcp service found, then a count
#
# IPv4 only. X4_PY names the folder that holds zeroconf and ifaddr; run.sh runs this with
# python3 -I, which ignores PYTHONPATH.
import os
import socket
import sys
import time

sys.path.insert(0, os.environ["X4_PY"])
from zeroconf import IPVersion, ServiceBrowser, ServiceInfo, Zeroconf, __version__  # noqa: E402

TYPE = "_x4hub._tcp.local."


def main():
    mode, addr, secs = sys.argv[1], sys.argv[2], float(sys.argv[-1])
    zc = Zeroconf(interfaces=[addr], ip_version=IPVersion.V4Only)
    print("ZEROCONF", __version__, "on", addr, flush=True)
    if mode == "register":
        name = sys.argv[3]
        info = ServiceInfo(TYPE, name + "." + TYPE, addresses=[socket.inet_aton(addr)], port=8123,
                           properties={"x4": "1"}, server=name + ".local.")
        zc.register_service(info)
        print("REGISTERED", name, flush=True)
        time.sleep(secs)
        zc.unregister_service(info)
    else:
        found = {}

        class Listener:
            def add_service(self, z, t, n):
                info = z.get_service_info(t, n, timeout=2000)
                found[n] = info
                if info:
                    print("FOUND", n, info.parsed_addresses(), info.port, info.server, flush=True)
                else:
                    print("FOUND", n, "no info", flush=True)

            def update_service(self, z, t, n):
                pass

            def remove_service(self, z, t, n):
                pass

        ServiceBrowser(zc, TYPE, Listener())
        time.sleep(secs)
        print("COUNT", len(found), flush=True)
    zc.close()


main()
