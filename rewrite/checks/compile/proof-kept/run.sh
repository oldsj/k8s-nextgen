#!/usr/bin/env bash
# A proof kept past its actor is refused: it borrows the actor it was made for, so a function
# cannot hand back a proof of an actor it made itself (E0515, a value referencing a local).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" proof-kept mistake-proof-kept E0515
