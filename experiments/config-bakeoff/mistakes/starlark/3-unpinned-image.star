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
    image = "registry.example/api:1.4.2",
    replicas = 3,
    memory = "1Gi",
    env = {
        "DB_PASSWORD": db_creds.key("password"),
        "LOG_LEVEL": "info",
    },
    calls = [ledger],
)
