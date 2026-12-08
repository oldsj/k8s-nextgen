# Two workloads that call each other.
workload "a" {
  image = "registry.example/x@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
  calls = [workload.b]
}
workload "b" {
  image = "registry.example/x@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
  calls = [workload.a]
}
