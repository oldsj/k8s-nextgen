# Base configuration: one secret, two workloads.

# The shared "web service" default. A block that names it in `defaults`
# starts from these values; arguments written in the block win.
locals {
  web_service = {
    priority = "standard"
    memory   = "768Mi"
  }
}

secret "db-creds" {}

workload "ledger" {
  defaults = local.web_service
  image    = "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
}

workload "api" {
  defaults = local.web_service
  image    = "registry.example/api:1.4.2"
  replicas = 3
  memory   = "1Gi"
  env = {
    DB_PASSWORD = key(secret.db-creds, "password")
    LOG_LEVEL   = "info"
  }
  calls = [workload.ledger]
}
