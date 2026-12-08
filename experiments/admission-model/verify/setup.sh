#!/usr/bin/env bash
# Independent verification of the admission model (see "Independent verification" in
# docs/research/spike-admission-model.md). Builds a scratch copy in experiments/.verify/admission-model
# with the jar path fixed, then runs everything there. The original model is never edited.
#   ./setup.sh && cd ../../.verify/admission-model
#   ./run.sh > rerun.txt          # rerun the note's table
#   ./probe_all.sh                # reachability probes (probes.txt); LONG=1 W=2 HEAP=3g BOX=600 ./probex.sh combined P_... for combined
#   ./mutate_all.sh; ./mutate_combined.sh   # planted bugs (mutations.txt, mutations_combined.txt)
#   ./extra.sh; ./extra2.sh <name>          # verifier's extra variants (MCX.tla)
set -e
here=$(cd "$(dirname "$0")" && pwd); dst="$here/../../.verify/admission-model"
mkdir -p "$dst"
cp "$here"/../{Admission.tla,MC.tla,run.sh,tlc.sh,trace.py} "$dst/"
cp "$here"/*.tla "$here"/*.sh "$dst/"; rm -f "$dst/setup.sh"
sed -i.bak 's#\.\./fencing-model/tools/tla2tools.jar#../../fencing-model/tools/tla2tools.jar#' "$dst/tlc.sh" && rm -f "$dst/tlc.sh.bak"
(cd "$dst" && ./run.sh >/dev/null)   # writes cfg/*.cfg, which the probes and mutations read
echo "ready: $dst"
