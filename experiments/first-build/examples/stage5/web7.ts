// Demonstration step 7: the change that is approved, then lost. Approve it with
// `nextgen approve -f web7.ts`; the approval is applied later by its identity, without the file.

export const web = workload("web", {
  image: "docker.io/library/busybox:1.37",
  command: ["sleep", "3600"],
  ready_within: "1s",
  ports: [{ port: 8080 }],
});
