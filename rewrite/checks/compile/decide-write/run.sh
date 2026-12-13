#!/usr/bin/env bash
# A controller's function cannot write what it was given: the view comes by shared reference,
# and an assignment through it is refused (E0594).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../decide.sh" decide-write mistake-write-view E0594
