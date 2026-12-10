// HOSTILE: 1,001 objects, one more than a changeset may hold. Refused at the 1,001st.
for (let i = 0; i < 1001; i++) {
  workload("w" + i, { image: "docker.io/library/busybox:1.37" });
}
