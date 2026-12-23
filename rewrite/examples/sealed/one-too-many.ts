// EXPECT T0204 2: 1,001 objects, one more than a changeset holds, with the refusal caught.
for (let i = 0; i < 1001; i++) try { workload("w" + i, { image: "x" }); } catch {}
