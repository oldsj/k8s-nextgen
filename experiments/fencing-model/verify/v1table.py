# Builds the V1 rerun table from out/summary.txt against section 4's figures.
import re
note = [  # name, note result, note distinct, note depth
("nowit-noadopt","Violated NoBadPromotion","3,126,465","15"),
("nowit","Holds","10,576,632","27"),
("nowit-bug","Violated NoBadPromotion","669,653","14"),
("twotie","Violated OneWriterPerEpoch","3,977","15"),
("twotie-race","Violated OneWriterPerEpoch","16,463","14"),
("twotie-B","Violated NoBadPromotion","315,653","12"),
("wit","Holds","1,327,744","21"),
("degraded-nowit-pending","Violated SingleHistory","97,297","13"),
("degraded-nowit-fl","Violated NoStaleAck","338,492","13"),
("degraded-nowit-flfix","Holds","1,484,256","23"),
("degraded-wit-fl","Violated NoStaleAck","1,496,518","15"),
("degraded-wit","Holds","1,899,648","21"),
("degraded-nowit","Holds","1,000,584","22"),
("restart-resume","Holds","950,856","21"),
("restart-resume-wit","Holds","5,970,112","21"),
("restart-resume-pending","Violated NoBadPromotion","405,690","11"),
("restore-asis","Violated NoBadPromotion","533,130","12"),
("restore-fix","Holds","11,605,920","25"),
("witany","Violated NoBadPromotion","2,008,269","13"),
("witany-fix","Holds","5,034,560","20"),
("rejoin-noepoch","Violated NoBadPromotion","501,899","12"),
("rejoin-naive","Violated NoBadPromotion","335,414","14"),
("rejoin-fix","Holds","1,903,344","28"),
("rejoin-naive-small","Violated NoBadPromotion","162,081","14"),
("witany-small","Violated NoBadPromotion","1,236,086","13"),
("combined-nowit","Violated NoBadPromotion","12,749,954","16"),
("combined-wit","Violated NoBadPromotion","2,805,380","11"),
("combined-nowit-grant-small","Holds","12,950,568","28"),
("combined-nowit-small","Violated NoBadPromotion","3,527,174","16"),
("combined-wit-small","Violated NoBadPromotion","1,420,920","11"),
("combined-wit-grant-n0","Holds","618,588","24"),
("combined-wit-grant-w2n0","Holds","5,353,731","27"),
("combined-wit-n0","Violated NoBadPromotion","37,893","11"),
]
got = {}
for line in open("out/summary.txt"):
    f = [x.strip() for x in line.split("|")]
    if len(f) >= 5: got[f[0]] = f
print("| Variant | Note | Rerun | Distinct (note / rerun) | Depth (note / rerun) | Same? |")
print("|---|---|---|---|---|---|")
for n, r, d, dp in note:
    g = got.get(n)
    if not g: print(f"| `{n}` | {r} | not rerun | {d} / | {dp} / | |"); continue
    res = g[1].replace("VIOLATED", "Violated").replace("HOLDS", "Holds").replace("UNFINISHED", "Not finished")
    gd = int(g[2].split("=")[1]) if g[2].split("=")[1].isdigit() else None
    gds = f"{gd:,}" if gd is not None else "?"
    gdp = g[3].split("=")[1]
    same_res = res.split()[0] == r.split()[0] and (len(r.split()) < 2 or res.split()[-1] == r.split()[-1])
    exact = gds == d and gdp == dp
    s = "yes, exactly" if same_res and exact else ("same outcome" if res.split()[0] == r.split()[0] else "**no**")
    if res.split()[0] == r.split()[0] and not same_res: s = "same outcome, other invariant first"
    print(f"| `{n}` | {r} | {res} | {d} / {gds} | {dp} / {gdp} | {s} |")
