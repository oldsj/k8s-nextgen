#!/usr/bin/env bash
# writer.sh: on the node, as root. Adds a row to the table restore_tick every 50 ms, each its own
# transaction, stamped by Postgres when its statement runs (clock_timestamp()), until the file
# RC_STOP exists. When psql ends, as it does while the database is held or restarted, it starts
# again a second later, through RC_PSQL, which finds the database's instance afresh each time.
#
#   RC_PSQL   a shell command that runs psql in the database with statements on its standard
#             input and rows one a line on its output (README.md gives the one for examples/tasks)
#   RC_STOP   the file that stops it (/run/rcheck2.stop); it is removed at the start
#
# It prints one line when it starts and one when it stops, with the number of times psql started.
set -u
: "${RC_PSQL:?RC_PSQL is not set: a command that runs psql in the database, statements on its standard input}"
STOP=${RC_STOP:-/run/rcheck2.stop}
rm -f "$STOP"
psql_() { eval "$RC_PSQL"; }
n=0
echo "writer: started $(date -u +%Y-%m-%dT%H:%M:%S.%6NZ), a row every 50 ms until $STOP exists"
while [ ! -e "$STOP" ]; do
	n=$((n + 1))
	{
		echo 'CREATE TABLE IF NOT EXISTS restore_tick (t timestamptz PRIMARY KEY DEFAULT clock_timestamp());'
		while [ ! -e "$STOP" ]; do
			echo 'INSERT INTO restore_tick DEFAULT VALUES;'
			sleep 0.05
		done
	} | psql_ >/dev/null 2>&1
	[ -e "$STOP" ] || sleep 1
done
echo "writer: stopped $(date -u +%Y-%m-%dT%H:%M:%S.%6NZ); psql started $n times"
