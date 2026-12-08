import re, sys
t = open(sys.argv[1]).read()
m = re.search(r"(?:Invariant|Action property) (\w+) is violated", t)
if m: res = "VIOLATED " + m.group(1)
elif "No error has been found" in t: res = "HOLDS"
elif re.search(r"^Error:", t, re.M) or "***Parse Error***" in t: res = "ERROR"
else: res = "UNFINISHED"
d = [x.replace(",", "") for x in re.findall(r"([\d,]+) distinct states found", t)]
dp = re.findall(r"depth of the complete state graph search is (\d+)", t) or re.findall(r"Progress\((\d+)\)", t)
print(f"{res} | distinct={d[-1] if d else '?'} | depth={dp[-1] if dp else '?'}")
