# Base configuration: one secret, two workloads.

def web_service(name, **fields):
    """The shared "web service" default. Anything the caller passes wins."""
    merged = {"priority": "standard", "memory": "768Mi"}
    merged.update(fields)
    return workload(name, **merged)

db_creds = secret("db-creds")

ledger = web_service(
    "ledger",
    image = "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
)

api = web_service(
    "api",
    image = "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
    replicas = 3,
    replicas = 5,
    memory = "1Gi",
    env = {
        "DB_PASSWORD": db_creds.key("password"),
        "LOG_LEVEL": "info",
    },
    calls = [ledger],
)
