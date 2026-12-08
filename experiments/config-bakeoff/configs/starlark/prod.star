# Production layer: every workload has at least 3 replicas.
# Evaluated after base.star, against the objects it defined.

for w in objects("Workload"):
    override(w, replicas = max(w.replicas, 3))
