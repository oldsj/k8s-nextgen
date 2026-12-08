// Diagnosis only: two layers each giving memory a default.
Secret: "db-creds": {}
Workload: ledger: image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
Workload: ledger: memory: *768Mi | _
