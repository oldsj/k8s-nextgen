workload("tz", { image: "busybox" });
if (objects("workload").length > 0) throw 0;
