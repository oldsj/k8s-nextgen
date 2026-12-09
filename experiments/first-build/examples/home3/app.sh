# The home trial's app (plans/home-trial.md, C8): a page behind a signed-in route that greets
# the signed-in person by name and counts visits in Postgres. The workload's command is
# sh -c "$(cat app.sh)". It uses the pinned Postgres image as it is, for its shell, psql and
# busybox's nc: nothing is built or published.
#
# Identity. The gateway sends the signed-in person in X-Nextgen-User and removes any such
# header a client sent. No workload declares a call to the app, so the gateway is the only
# sender the node lets reach it; the app trusts the header for that reason.
#
# The password. The secret is a file owned by the app's user, mode 0400. psql reads it through
# a password file the app writes at start, in its own memory, mode 0600: the password is in no
# process's environment and no command line.
set -u
umask 077
printf '*:*:*:*:%s\n' "$(cat /run/secrets/pg-password)" >/tmp/pgpass
export PGPASSFILE=/tmp/pgpass PGHOST=pg PGUSER=postgres PGDATABASE=app PGCONNECT_TIMEOUT=5
until psql -X -q -c 'create table if not exists visits (id int primary key, n bigint not null)' 2>/tmp/err; do
	echo "waiting for the database: $(tail -1 /tmp/err)"
	sleep 2
done
echo "the database answers; serving on port 8080"
cat >/tmp/serve.sh <<'SERVE'
#!/bin/sh
# One connection: the request on stdin, the answer on stdout.
read -r line || exit 0
line=${line%?}
path=${line#* }
path=${path%% *}
user=
while IFS= read -r h; do
	h=${h%?}
	[ -z "$h" ] && break
	case $h in [Xx]-[Nn][Ee][Xx][Tt][Gg][Ee][Nn]-[Uu][Ss][Ee][Rr]:*) user=${h#*:} ;; esac
done
user=$(printf '%s' "$user" | tr -cd 'A-Za-z0-9 ._@+-' | sed 's/^ *//')
answer() { printf 'HTTP/1.1 %s\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s\n' "$1" "$2"; }
case $path in
/ | /\?*) ;;
*)
	answer "404 Not Found" "<p>Not found.</p>"
	exit 0
	;;
esac
[ -n "$user" ] || {
	answer "403 Forbidden" "<p>No signed-in person.</p>"
	exit 0
}
n=$(psql -X -At -c 'insert into visits values (1, 1) on conflict (id) do update set n = visits.n + 1 returning n' 2>/dev/null | head -1)
case $n in '' | *[!0-9]*)
	answer "503 Service Unavailable" "<p>The database did not answer.</p>"
	exit 0
	;;
esac
echo "visit $n" >&2
answer "200 OK" "<p>Hello, $user.</p><p>Visit number $n.</p>"
SERVE
chmod 755 /tmp/serve.sh
exec nc -lk -p 8080 -e /tmp/serve.sh
