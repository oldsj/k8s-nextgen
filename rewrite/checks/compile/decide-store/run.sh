#!/usr/bin/env bash
# A controller's function cannot reach the store: ng-decide depends on no crate, so a path into
# the store's crate does not resolve (E0433). checks/deps.sh fails on any dependency it adds.
exec bash "$(dirname "${BASH_SOURCE[0]}")/../decide.sh" decide-store mistake-store E0433
