#!/usr/bin/env bash
# A controller's function cannot read the clock: ng-decide is #![no_std], so `std` does not
# resolve (E0433). checks/deps.sh fails on an `extern crate std` that would bring it back.
exec bash "$(dirname "${BASH_SOURCE[0]}")/../decide.sh" decide-clock mistake-clock E0433
