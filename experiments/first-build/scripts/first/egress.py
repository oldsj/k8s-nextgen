"""List the outbound connections a measured machine opened, and judge them (plans/first-fifteen-minutes.md,
slice 9, the plan's 9.7). Run by scripts/first/measure.sh as:

  python3 -I egress.py TEXT FACTS PAGE

and by hand the same way on a work folder's saved egress.txt, egress-facts.txt and getting-started.md.
FACTS holds what measure.sh read from the machine, one fact a line: the default routes as `ip -o
route` prints them (the uplinks are their devices), then "resolver ADDR", "time ADDR|NAME", "dhcp ADDR"
and "archive HOST". The registry is the first part of the first `image:` on PAGE.

TEXT is what `tcpdump -r FILE -nn -v -tt` printed for the recorder's capture files, one after another,
from a capture on the "any" interface (LINUX_SLL2: each packet names its interface and direction).
The recorder keeps every UDP packet, every DNS packet, the first packet (SYN, no ACK) of every TCP
connection, IPv4 and IPv6, and ICMP echo requests.

The rules:
- A connection is a packet sent out of an uplink (the interfaces of the machine's default routes):
  a TCP SYN, the first UDP packet of a (source port, destination, port), or an echo request. Retries
  of the same SYN count once. Packets to broadcast, multicast or link-local addresses are not
  connections to an address outside the machine and are counted apart.
- A destination's name comes from the last DNS answer, on any interface, that held its address
  before the connection was opened: the answer's owner name, followed back through its CNAMEs to
  the name that was asked.
- It is allowed when it is:
    the machine's resolver: port 53 to a resolver address;
    the machine's time source: port 123 to a time address, or to a name that is a time name;
    the machine's DHCP server: port 67 to a dhcp address (the server of the machine's lease),
      for the lease the machine renews at each boot;
    the distribution's package archive: a name that is an archive host (from the machine's apt
      sources);
    the image registry and its blob store: a name of the registry of the page's image (such as
      docker.io), from REGISTRIES below;
    the distribution's own services, reached by the operating system and not by the cluster:
      exactly the names in DISTRIBUTION below, no pattern.
  Anything else fails, an address with no name included.
It prints the list grouped by what it is and by name, then one line "verdict pass: SENTENCE", the
sentence saying what the cluster's install and pull reached and how many services of its own the
operating system reached, or "verdict fail: WHAT, WHAT".
"""

import ipaddress
import re
import sys

# The names each registry serves its manifests, its tokens and its blobs from. Docker Hub sends a
# blob to a CDN by redirect: CloudFront in the run of first11, and the other stores it has used.
REGISTRIES = {
    "docker.io": [
        r"registry-1\.docker\.io",
        r"index\.docker\.io",
        r"auth\.docker\.io",
        r"production\.cloudflare\.docker\.com",
        r"production\.cloudfront\.docker\.com",
        r"docker-images-prod\.[0-9a-f]+\.r2\.cloudflarestorage\.com",
    ],
}

# The services Ubuntu 24.04's cloud image reaches by itself, seen in the run of first11: snapd's
# store at every boot, and four reached while install's apt ran (only timing suggests they come from
# the distribution's apt hooks). Exact names; a wider pattern would let more through unseen.
DISTRIBUTION = {
    "api.snapcraft.io",
    "contracts.canonical.com",
    "esm.ubuntu.com",
    "livepatch.canonical.com",
    "motd.ubuntu.com",
}
DISTRO = "the distribution's own services, reached by the operating system and not by the cluster"

HEAD = re.compile(r"^(\d+\.\d+) (\S+)\s+(In|Out|B|M|P)\s+(IP6?) ")
PORTS = re.compile(r"\s(\S+)\.(\d+) > (\S+)\.(\d+): (.*)$")
NOPORTS = re.compile(r"\s(\S+) > (\S+): (ICMP6?) (.*)$")
RR = re.compile(r"(\S+)\. (A|AAAA|CNAME) ([^\s,]+)")


def records(text):
    """Join tcpdump's continuation lines (indented) to the packet line they belong to."""
    cur = None
    for line in text.splitlines():
        if line.startswith((" ", "\t")) and cur is not None:
            cur += " " + line.strip()
            continue
        if cur is not None:
            yield cur
        cur = line if HEAD.match(line) else None
    if cur is not None:
        yield cur


def local_only(addr):
    try:
        a = ipaddress.ip_address(addr)
    except ValueError:
        return False
    if a.is_multicast or a.is_link_local or a.is_loopback:
        return True
    return str(a) == "255.255.255.255"


def main(argv):
    if len(argv) != 3:
        sys.exit("usage: egress.py TEXT FACTS PAGE")
    text_path, facts_path, page_path = argv
    opts = {"uplink": [], "resolver": [], "time": [], "dhcp": [], "archive": []}
    with open(facts_path, encoding="utf-8") as f:
        for line in f:
            w = line.split()
            if len(w) >= 2 and w[0] in opts:
                opts[w[0]].append(w[1].rstrip(".").lower())
            m = re.search(r" dev (\S+)", line)
            if w and w[0] == "default" and m and m.group(1) not in opts["uplink"]:
                opts["uplink"].append(m.group(1))
    with open(page_path, encoding="utf-8") as f:
        m = re.search(r'image: "([^/"]*)/', f.read())
    reg = m.group(1) if m else ""
    if reg not in REGISTRIES:
        print("verdict fail: the registry %r is not one this check knows the names of" % reg)
        return 1
    reg_re = re.compile("^(" + "|".join(REGISTRIES[reg]) + ")$")
    with open(text_path, encoding="utf-8", errors="replace") as f:
        text = f.read()

    owner = {}  # address -> name, from the latest answer seen so far
    asked = {}  # CNAME target -> the name that pointed to it
    seen = set()
    conns = []  # (proto, dst, port, name)
    apart = 0
    for rec in records(text):
        h = HEAD.match(rec)
        dev, direction = h.group(2), h.group(3)
        m = PORTS.search(rec)
        if m:
            src, sport, dst, dport, rest = m.groups()
            if sport == "53" and re.match(r"\d+ \d+/\d+/\d+ ", rest):
                for name, typ, val in RR.findall(rest):
                    name = name.lower()
                    if typ == "CNAME":
                        asked[val.rstrip(".").lower()] = name
                    else:
                        owner[val] = name
            if "proto TCP" in rec or "next-header TCP" in rec:
                if not re.search(r"Flags \[S\]", rest):
                    continue
                proto = "tcp"
            elif "proto UDP" in rec or "next-header UDP" in rec:
                proto = "udp"
            else:
                continue
        else:
            m = NOPORTS.search(rec)
            if not m or "echo request" not in m.group(4):
                continue
            src, dst, proto, sport, dport = m.group(1), m.group(2), "icmp", "", "echo"
        if direction != "Out" or dev not in opts["uplink"]:
            continue
        key = (proto, sport, dst, dport)
        if key in seen:
            continue
        seen.add(key)
        if local_only(dst):
            apart += 1
            continue
        # The answer's owner name, then back through the CNAMEs to the name that was asked.
        names = [owner[dst]] if dst in owner else []
        while names and names[-1] in asked and len(names) < 10:
            names.append(asked[names[-1]])
        conns.append((proto, dst, dport, names))

    def what(proto, dst, port, names):
        if port == "53" and dst in opts["resolver"]:
            return "the machine's resolver"
        if port == "123" and (dst in opts["time"] or any(n in opts["time"] for n in names)):
            return "the machine's time source"
        if port == "67" and dst in opts["dhcp"]:
            return "the machine's DHCP server"
        if any(n in opts["archive"] for n in names):
            return "the distribution's package archive"
        if any(reg_re.match(n) for n in names):
            return "the image registry and its blob store (%s)" % reg
        if any(n in DISTRIBUTION for n in names):
            return DISTRO
        return ""

    groups = {}
    bad = {}
    for proto, dst, port, names in conns:
        w = what(proto, dst, port, names)
        # Grouped by the name that was asked; an address with no name stands for itself.
        shown = names[-1] if names else dst
        if not w and not names:
            shown = dst + ", an address no answer on the machine named"
        g = groups.setdefault(w or "OTHER", {}).setdefault(shown, {"n": 0, "addrs": set(), "ports": set()})
        g["n"] += 1
        g["addrs"].add(dst)
        g["ports"].add("%s %s" % (proto, port))
        if not w:
            bad[shown] = bad.get(shown, 0) + 1
    order = [
        "the distribution's package archive",
        "the image registry and its blob store (%s)" % reg,
        "the machine's resolver",
        "the machine's time source",
        "the machine's DHCP server",
        DISTRO,
        "OTHER",
    ]
    for w in order:
        if w not in groups:
            continue
        print(("not allowed:" if w == "OTHER" else w + ":"))
        for shown, g in sorted(groups[w].items()):
            print("  %s: %d connection%s, %s, to %d address%s" % (
                shown, g["n"], "" if g["n"] == 1 else "s", ", ".join(sorted(g["ports"])),
                len(g["addrs"]), "" if len(g["addrs"]) == 1 else "es"))
    print("connections %d; broadcast, multicast and link-local packets, not counted: %d" % (len(conns), apart))
    if bad:
        print("verdict fail: " + ", ".join("%s (%d)" % (k, v) for k, v in sorted(bad.items())))
        return 1
    if not conns:
        print("verdict fail: no outbound connection was recorded at all, so the recorder saw nothing")
        return 1
    def names_of(w):
        return ", ".join(sorted(groups.get(w, {})))
    arch, regw = "the distribution's package archive", "the image registry and its blob store (%s)" % reg
    reached = [("the package archive (%s)" % names_of(arch)) if arch in groups else "",
               ("the image registry and its blob store (%s)" % names_of(regw)) if regw in groups else ""]
    reached = " and ".join(r for r in reached if r) or "nothing off the machine"
    nd = len(groups.get(DISTRO, {}))
    own = ("no service of its own" if nd == 0 else
           "%d service%s of its own (%s)" % (nd, "" if nd == 1 else "s", names_of(DISTRO)))
    mine = [w.replace("the machine's ", "") for w in ("the machine's resolver", "the machine's time source",
                                                       "the machine's DHCP server") if w in groups]
    rest = ("; and the rest went to the machine's own " + ", ".join(mine[:-1]) + (" and " if len(mine) > 1 else "")
            + mine[-1]) if mine else ""
    print("verdict pass: the cluster's install and pull reached only %s; the operating system reached %s%s"
          % (reached, own, rest))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
