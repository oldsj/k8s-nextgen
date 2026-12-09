# store-faults: rerunning a scenario

The plan is [PLAN.md](PLAN.md); the results note is [docs/research/store-incident-replay.md](../../docs/research/store-incident-replay.md).

Everything reads the context, namespace and node from `experiments/local.env` (`SPIKE_KCTX`, `SPIKE_NS`, `SPIKE_NODE`). Two pods, `sf-0` (timed runs, under the benchmark lock) and `sf-1` (correctness runs), hold the binaries under `/work/bin/<commit>/` and the seed templates under `/work/tpl/<commit>/`.

```sh
cd experiments/store-faults
scripts/pods.sh up                       # only if the pods are gone; SF_PRIVILEGED=1 is needed on this cluster
FIRSTBUILD_REV=4e7f572 SF_BUILD_DIR=$HOME/sfbuild/b scripts/build.sh copy   # build sf for a commit, copy it to both pods
# a new commit with the same on-disk format can share the templates:
#   kubectl exec sf-0 -- ln -sfn /work/tpl/9aa4194 /work/tpl/<commit>   (and on sf-1), or scripts/seed.sh
scripts/calibrate.sh                     # the emulator's gates G1 to G5 (results/calibration/)
```

One run per scenario, at a commit and a start setting (`DBCHECK` is `rebuild`, `full`, `quick` or `off`; empty uses the member's default). Results land in `results/s<N>/<run>@<commit>-<setting>/`.

| Scenario | Command |
|---|---|
| 1, a 20 s stall (1a; 1e restarts during it; 1f slow syncs) | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild scripts/run.sh s1 1a` |
| 2, CPU steal, short form (5 minutes) | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild scripts/run.sh s2 2a5` |
| 3, a crash at a point then a cut (one run) | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild POD=sf-1 scripts/run.sh one 3a-apply-mid-strict` |
| 3, three random honest cuts | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild POD=sf-1 scripts/run.sh one 3b-01` |
| 4, a runaway writer, short form (5 minutes) | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild scripts/run.sh s4 4a5` |
| 5, a lost flush, in order (5a) and out of order (5b), window 5 s | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild POD=sf-1 scripts/run.sh one 5a-5-1 5b-5-01` |
| 6, steady state on the measured distribution | `FIRSTBUILD_REV=4e7f572 DBCHECK=rebuild scripts/run.sh s6 6a` |

`scripts/run.sh` takes the lock for `sf-0` runs itself, polls every 30 s and copies the results back; files over 800 KB go to `~/.cache/store-faults-big`. Run IDs and their arguments are in `scripts/in-pod/sfrun.sh`. Then:

```sh
python3 -I scripts/evaluate.py           # every rule, into results/evaluation.md and .json
scripts/pods.sh down                     # when finished
```

The per-run files under `results/s1`, `results/s3`, `results/s5` and `results/s6` (about 58 MB) are not in the repository. `results/evaluation.md` and `results/evaluation.json` hold every rule's result for every run, and `results/calibration/` the emulator's gates.
