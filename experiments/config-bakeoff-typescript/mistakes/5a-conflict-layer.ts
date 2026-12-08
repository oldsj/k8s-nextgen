// MISTAKE 5, in two places: the base declares api with replicas 3, and this
// layer declares api again with replicas 5.
import { ledger } from "../configs/plain/base";

workload("api", {
  image: "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
  replicas: 5,
  calls: [ledger],
});
