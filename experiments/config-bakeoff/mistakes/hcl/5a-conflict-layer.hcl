# A second file, evaluated together with base.hcl, that disagrees with it.
workload "api" {
  image    = "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b"
  replicas = 5
}
