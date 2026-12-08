# Production layer: every workload has at least 3 replicas.
# Applied after every workload block has been evaluated; `self` is the workload.

patch "workload" {
  replicas = max(self.replicas, 3)
}
