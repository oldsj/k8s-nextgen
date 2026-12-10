#!/bin/bash
# The controller model, slice 2, attack 5: six workers against four server readers. The
# build log's "Found wrong": a read that waits 1.5 s for a reader fails and the invocation is
# tried again; no script showed it. This runs controllers-slice2-busy.sh with several people
# writing new workloads at once and no pause, so that invocations, admission, the feed's own
# reads and the audit scan's walk of the outcome table compete for the four readers.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-readers.sh
#
# What to read in its output: controller_retries and the lines about busy readers (does a
# read ever fail?); whether a scan after the load decides anything (a trigger the feed
# dropped because its own read failed is a missed trigger); and whether every workload has
# an instance (a controller starved for ever would leave one without).
PERSONS=${PERSONS:-6} WRITERS=${WRITERS:-8} PAUSE=${PAUSE:-0s} SECS=${SECS:-60} exec bash "$(dirname "$0")/controllers-slice2-busy.sh"
