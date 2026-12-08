#!/bin/bash
# initdb.sh <pgdata>
set -eu
mkdir -p $1; chown 999:999 $1; chmod 700 $1
su postgres -c "/usr/lib/postgresql/17/bin/initdb -D $1 --auth=trust -U postgres" >/dev/null
echo "host all all 0.0.0.0/0 trust" >> $1/pg_hba.conf
