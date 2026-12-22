#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2029,SC2034 # commands quoted to run on a machine; variables sent to it by vars
# backup-target.sh: a backup target on another machine for an install that is already running,
# with data (plans/lose-the-machine.md, "Build log: standbak"). It is written for a person to run
# by hand on a live install: each form first reads, then prints what it will change, and changes
# nothing until the person types yes (or gives --yes). A check that fails stops it before any
# change. Run twice, a form finds nothing to change and says so. No form restarts a workload,
# the server or the agent.
#
#   backup-target.sh target up --dir DIR [--name NAME] [--port PORT] [--yes]
#   backup-target.sh enable --dir DIR [--yes]
#   backup-target.sh enable --dir DIR --volume TENANT/NAME --every DURATION [--yes]
#   backup-target.sh check --dir DIR --volume TENANT/NAME
#   backup-target.sh kept --dir DIR --declarations FOLDER --out FOLDER [--yes]
#   backup-target.sh offline --kept FOLDER --volume TENANT/NAME
#   backup-target.sh selftest      # no machine: the file comparison, and its break
#
# The machines are ssh aliases from the environment, never from experiments/local.env:
#   BAK_TARGET_SSH   the target machine (target up). Ubuntu 24.04 or like it, amd64, sudo -n.
#   BAK_INSTALL_SSH  the install's machine (enable, check, kept, offline), root through sudo -n.
#   BAK_SSH_CONFIG   optional: the ssh configuration file both are read from.
# Their names and addresses are never printed. The two must be different machines.
#
# DIR is a folder on this laptop, mode 0700, that target up makes and every other form reads:
# the target's small certificate authority (ca.key, ca.pem), the server's certificate and key,
# the credential the cluster writes with (credential, USER:PASSWORD), its hash for the server
# (htpasswd), target.env (the name, port and user), and root.backup-target.json, the target's
# declaration as enable applied it. Keep DIR as long as the target is in use: ca.key signs the
# server's certificate, and credential is the only copy of the password outside the install.
#
# target up, on BAK_TARGET_SSH: rest-server 0.15.0, the release's tarball checked against its
# pinned SHA-256 (the one scripts/lose-the-machine.sh uses), in /opt/nextgen-backup-target; the
# repositories under /var/lib/nextgen-backup-target/data; a system user nextgen-target that runs
# it; the unit nextgen-backup-target.service, enabled, so it is back after a reboot. It serves
# https on PORT (default 8000) with --append-only and --private-repos: the credential may write
# and read its own repositories and may not delete. NAME is how the install reaches the target,
# a DNS name or an IPv4 address: the certificate names it, and nothing else is told it. It
# refuses a machine with an install of nextgen (/etc/nextgen): the target belongs elsewhere.
#
# enable, on BAK_INSTALL_SSH: restic from the distribution if it is missing, its version checked
# as install.sh --backup does (0.16.4 or newer); /etc/nextgen/backup.cred (0600) and
# /etc/nextgen/backup-ca.pem; in /etc/nextgen/backup.env the lines NEXTGEN_BACKUP_REPO (the
# address with /store), NEXTGEN_BACKUP_CREDENTIAL and NEXTGEN_BACKUP_CA, every other line kept;
# the secret backup-target (username, password) in the root tenant; one run of the store's own
# backup at once (nextgen-backup.service, whose hourly timer the install already enabled), so
# that a good backup of the store is at the target before the target is declared; then the
# backup_target default in the root tenant, through plan and apply. The token is the install's
# owner token on that machine, found by nextgen itself: never on a command line.
#   In this build a volume is backed up unless it says backup: off, at its backup_every (24h by
# default). So declaring the target starts backups of every such volume, at once. enable lists
# them, with their periods, before it changes anything, and prints for each the one change that
# sets its period. enable --volume TENANT/NAME --every DURATION makes exactly that change: a put
# of the volume with every field as it is but backup_every, shown by plan first. It refuses the
# apply when the plan changes anything else, names any other object, or says restart, replace,
# stops, starts or holds; and refuses a volume that says backup: off (turning it on is a change
# to its declarations, not this script's). It records each workload that mounts the volume
# (its instance and generation) before the apply and after, and says if one started again.
#
# check, on BAK_INSTALL_SSH, reads only: the newest backup of the store and of the volume are at
# the target, each tagged with this store; get volume_backup names the same newest, or one the
# target lists when the run that just ended is not yet recorded; R0307 and
# R0308 are not open on the volume, nor R0901 on the target; backup.last says ok. Then it
# fetches the volume's newest backup (nextgen backup fetch) into a folder of its own under
# /var/tmp on that machine, removed after, and compares it with the live volume file by file:
# every file not written since the backup was taken (by its mtime, with 30 s of margin) must be
# in the backup with the same SHA-256; files written since are counted and compared by presence
# only. It takes no snapshot of the volume, and says which files it compared which way.
#
# kept writes into --out the three things a recovery needs and nothing else: recovery.key (the
# install's root key file, copied, its SHA-256 checked against the original, and the original
# checked with `nextgen backup key check` against the running store's sealed file);
# declarations/ (the folder --declarations names, copied; with root.backup-target.json added
# from DIR when no file there declares a backup_target); and the target's address, authority
# and credential (target.address, target.ca.pem, target.credential). Files 0600, folders 0700.
# It never prints a value. --out must be empty or hold only what kept writes.
#
# offline, on this laptop with only the kept folder (plus nextgen and restic here: NEXTGEN and
# RESTIC name them, else nextgen is built from this tree and restic is taken from PATH): fetches
# the store's newest backup and the volume's newest backup from the target, with no cluster, and
# compares the volume's files with the live volume on BAK_INSTALL_SSH as check does. The
# fetched files are removed after. This laptop must reach the target's address.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
say() { printf '%s\n' "$*"; }
die() { say "FAIL $FORM: $*" >&2; exit 1; }
FORM=${1:-}
case $FORM in
target) [ "${2:-}" = up ] || { say "usage: backup-target.sh target up --dir DIR [--name NAME] [--port PORT] [--yes]" >&2; exit 1; }; FORM="target up"; shift 2 ;;
enable | check | kept | offline | selftest) shift ;;
*)
	sed -n '/^#   backup-target.sh /s/^#   //p' "$0" >&2
	exit 1
	;;
esac

DIR="" NAME="" PORT="" YES=0 VOLUME="" EVERY="" DECL="" OUTD="" KEPTD=""
while [ $# -gt 0 ]; do
	case $1 in
	--dir) DIR=${2:-}; shift 2 ;;
	--name) NAME=${2:-}; shift 2 ;;
	--port) PORT=${2:-}; shift 2 ;;
	--volume) VOLUME=${2:-}; shift 2 ;;
	--every) EVERY=${2:-}; shift 2 ;;
	--declarations) DECL=${2:-}; shift 2 ;;
	--out) OUTD=${2:-}; shift 2 ;;
	--kept) KEPTD=${2:-}; shift 2 ;;
	--yes) YES=1; shift ;;
	*) die "unknown flag $1" ;;
	esac
done

# Fixed: what the target runs and where. The pin is lose-the-machine.sh's.
RS_VER=0.15.0
RS_SHA=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007
RUSER=cluster
TB=/opt/nextgen-backup-target
TD=/var/lib/nextgen-backup-target
TUNIT=nextgen-backup-target
TGROUP=nextgen-target
SECRET=backup-target
STATE=/etc/nextgen/backup-target.state # the secret's version this script set, and the credential's hash
RMIN=0.16.4

CLEAN=""
trap '[ -n "$CLEAN" ] && rm -rf "$CLEAN"' EXIT
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi; }
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
[ -n "${BAK_SSH_CONFIG:-}" ] && SSHO=(-F "$BAK_SSH_CONFIG" "${SSHO[@]}")
hostof() { ssh "${SSHO[@]}" -G "$1" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }'; }
need_machines() { # need_machines target|install|both
	case $1 in target | both) [ -n "${BAK_TARGET_SSH:-}" ] || die "BAK_TARGET_SSH must name the target machine (an ssh alias); nothing was changed" ;; esac
	case $1 in install | both) [ -n "${BAK_INSTALL_SSH:-}" ] || die "BAK_INSTALL_SSH must name the install's machine (an ssh alias); nothing was changed" ;; esac
	if [ -n "${BAK_TARGET_SSH:-}" ] && [ -n "${BAK_INSTALL_SSH:-}" ]; then
		[ "$BAK_TARGET_SSH" != "$BAK_INSTALL_SSH" ] && [ "$(hostof "$BAK_TARGET_SSH")" != "$(hostof "$BAK_INSTALL_SSH")" ] ||
			die "BAK_TARGET_SSH and BAK_INSTALL_SSH reach the same machine: a target on the install's own machine is lost with it; nothing was changed"
	fi
}
# onT / onI: a script on stdin, run as root on the target / the install. The first lines of the
# script are the variables it needs, quoted here.
onT() { ssh "${SSHO[@]}" "$BAK_TARGET_SSH" 'sudo -n bash -s'; }
onI() { ssh "${SSHO[@]}" "$BAK_INSTALL_SSH" 'sudo -n bash -s'; }
putI() { ssh "${SSHO[@]}" "$BAK_INSTALL_SSH" "sudo -n install -D -m $2 -o root -g root /dev/stdin $1"; } # putI PATH MODE <FILE
vars() { # vars NAME...: NAME=value lines, quoted for bash
	local v
	for v in "$@"; do printf '%s=%q\n' "$v" "${!v}"; done
}
confirm() {
	if [ "$YES" = 1 ]; then say "   (--yes: making them)"; return 0; fi
	if [ -t 0 ]; then
		printf 'Make these changes? Type yes: '
		local a
		read -r a
		[ "$a" = yes ] && return 0
	fi
	die "nothing was changed: type yes when asked, or run again with --yes"
}
need_dir() {
	[ -n "$DIR" ] || die "--dir DIR: the folder target up made; nothing was changed"
	[ -f "$DIR/target.env" ] && [ -f "$DIR/ca.pem" ] && [ -f "$DIR/credential" ] || die "$DIR holds no target (target.env, ca.pem, credential): run target up first; nothing was changed"
	# shellcheck disable=SC1091
	. "$DIR/target.env"
	ADDRESS=https://$NAME:$PORT/$RUSER
	STORE_REPO=$ADDRESS/store
}

# The comparison of a fetched backup with a live volume (check and offline): manifest DIR
# prints one JSON object of every file's size, SHA-256 and mtime; compare reads two of them.
COMPARE_PY='import hashlib, json, os, sys
def manifest(top):
    out = {}
    for d, dirs, files in os.walk(top):
        dirs.sort()
        for f in sorted(files):
            p = os.path.join(d, f)
            r = os.path.relpath(p, top)
            st = os.lstat(p)
            if os.path.islink(p):
                out[r] = {"link": os.readlink(p), "size": 0, "mtime": st.st_mtime}
                continue
            if not os.path.isfile(p):
                continue
            h = hashlib.sha256()
            try:
                with open(p, "rb") as fh:
                    for b in iter(lambda: fh.read(1 << 20), b""):
                        h.update(b)
            except OSError as e:
                out[r] = {"error": str(e), "size": st.st_size, "mtime": st.st_mtime}
                continue
            out[r] = {"sha": h.hexdigest(), "size": st.st_size, "mtime": st.st_mtime}
    return out
if sys.argv[1] == "manifest":
    json.dump(manifest(sys.argv[2]), sys.stdout)
    sys.exit(0)
# compare FETCHED.json LIVE.json TAKEN_EPOCH
f, l, taken = json.load(open(sys.argv[2])), json.load(open(sys.argv[3])), float(sys.argv[4])
marker = ".nextgen-empty-volume"
if list(f) == [marker] and not l:
    print("ok the backup records the volume empty, and the live volume is empty")
    sys.exit(0)
same = changed = bad = 0
sbytes = 0
bads = []
for p, e in sorted(l.items()):
    if e["mtime"] >= taken - 30:
        changed += 1
        continue
    g = f.get(p)
    key = "link" if "link" in e else "sha"
    if g is None or g.get(key) != e.get(key) or "error" in e:
        bad += 1
        bads.append(p + (" (not in the backup)" if g is None else " (differs)"))
        continue
    same += 1
    sbytes += e["size"]
gone = len([p for p in f if p not in l])
fb = sum(e["size"] for e in f.values())
lb = sum(e["size"] for e in l.values())
line = ("%d files not written since the backup was taken match it by SHA-256 (%d bytes); %d written since, compared by presence only; "
        "%d in the backup and gone from the live volume since; the backup %d files, %d bytes; the live volume %d files, %d bytes") % (
        same, sbytes, changed, gone, len(f), fb, len(l), lb)
if bad or (same == 0 and l):
    print("bad " + line + ("; differ: " + ", ".join(bads[:10]) if bads else "; no file could be compared by content"))
    sys.exit(1)
print("ok " + line)'

# ======================================================================================
target_up() {
	need_machines target
	[ -n "$DIR" ] || die "--dir DIR: a folder on this laptop for the target's authority and credential; nothing was changed"
	local old_name="" old_port=""
	if [ -f "$DIR/target.env" ]; then
		old_name=$(sed -n 's/^NAME=//p' "$DIR/target.env") old_port=$(sed -n 's/^PORT=//p' "$DIR/target.env")
		[ -z "$NAME" ] || [ "$NAME" = "$old_name" ] || die "$DIR is a target named $old_name, not $NAME: a new name needs a new folder (and enable again); nothing was changed"
		[ -z "$PORT" ] || [ "$PORT" = "$old_port" ] || die "$DIR is a target on port $old_port, not $PORT; nothing was changed"
		NAME=$old_name PORT=$old_port
	fi
	PORT=${PORT:-8000}
	[ -n "$NAME" ] || die "--name NAME: how the install reaches the target, a DNS name or an IPv4 address; nothing was changed"
	printf '%s' "$NAME" | grep -Eq '^[A-Za-z0-9.-]+$' || die "--name $NAME is neither a DNS name nor an IPv4 address; nothing was changed"
	printf '%s' "$PORT" | grep -Eq '^[0-9]+$' && [ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] || die "--port must be 1024 to 65535; nothing was changed"
	local san="DNS:$NAME"
	printf '%s' "$NAME" | grep -Eq '^[0-9]+(\.[0-9]+){3}$' && san="IP:$NAME"

	# The laptop's half: the authority, the server's certificate and the credential, made once.
	local made=""
	if [ ! -f "$DIR/target.env" ]; then
		[ ! -e "$DIR" ] || [ -z "$(ls -A "$DIR" 2>/dev/null)" ] || die "$DIR is not empty and holds no target.env: give a new folder; nothing was changed"
		say "== target up: on this laptop, in $DIR (mode 0700): a certificate authority for the target, its server certificate for $NAME, a credential"
		confirm
		(
			umask 077
			mkdir -p "$DIR" && chmod 700 "$DIR" && cd "$DIR" || exit 1
			openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 -subj "/CN=nextgen backup target authority" -keyout ca.key -out ca.pem 2>/dev/null &&
				openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$NAME" -keyout server.key -out server.csr 2>/dev/null &&
				printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$san" >server.ext &&
				openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 3650 -extfile server.ext -out server.pem 2>/dev/null &&
				rm -f server.csr server.ext ca.srl || exit 1
			p=$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')
			printf '%s:%s\n' "$RUSER" "$p" >credential
			printf '%s:{SHA}%s\n' "$RUSER" "$(printf %s "$p" | openssl dgst -binary -sha1 | base64)" >htpasswd
			printf 'NAME=%s\nPORT=%s\n' "$NAME" "$PORT" >target.env
			chmod 644 ca.pem server.pem
		) || die "making the authority and credential in $DIR"
		made=" (made now)"
	fi
	[ "$(stat -f %Lp "$DIR" 2>/dev/null || stat -c %a "$DIR")" = 700 ] || die "$DIR is readable by others: chmod 700 it; nothing was changed"
	local h_pw h_pem h_key unit h_unit
	h_pw=$(sha "$DIR/htpasswd") h_pem=$(sha "$DIR/server.pem") h_key=$(sha "$DIR/server.key")
	unit="[Unit]
Description=nextgen backup target: restic rest-server, append-only, private repositories (backup-target.sh)
Wants=network-online.target
After=network-online.target

[Service]
User=$TGROUP
Group=$TGROUP
ExecStart=$TB/rest-server --listen :$PORT --path $TD/data --append-only --private-repos --htpasswd-file $TB/htpasswd --tls --tls-cert $TB/tls.pem --tls-key $TB/tls.key
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$TD

[Install]
WantedBy=multi-user.target
"
	h_unit=$(printf '%s' "$unit" | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -c1-64)

	# The target's half, read first.
	say "== target up: reading the target machine"
	local insp
	insp=$({
		vars TB TD TUNIT TGROUP PORT RS_VER h_pw h_pem h_key h_unit
		cat <<'EOF'
set -u
s() { [ -f "$1" ] && sha256sum "$1" | cut -c1-64; }
[ "$(uname -m)" = x86_64 ] || { echo "refuse the target is $(uname -m); the pinned rest-server is linux amd64"; exit 0; }
[ -e /etc/nextgen ] && { echo "refuse this machine holds an install of nextgen (/etc/nextgen): the target belongs on another machine"; exit 0; }
for c in curl tar sha256sum systemctl ss; do command -v $c >/dev/null || { echo "refuse $c is missing"; exit 0; }; done
listener=$(ss -Hltnp "sport = :$PORT" 2>/dev/null | head -1)
active=$(systemctl is-active $TUNIT 2>/dev/null)
if [ -n "$listener" ] && [ "$active" != active ]; then echo "refuse port $PORT is taken by another program: $(printf '%s' "$listener" | sed 's/.*users:/users:/')"; exit 0; fi
v=$("$TB/rest-server" --version 2>/dev/null | head -1)
case $v in *"$RS_VER"*) echo "same rest-server $RS_VER in $TB" ;; *) echo "new rest-server $RS_VER into $TB, its release tarball checked against the pinned SHA-256" ;; esac
id -u $TGROUP >/dev/null 2>&1 && echo "same the system user $TGROUP" || echo "new the system user $TGROUP, which runs rest-server"
[ -d "$TD/data" ] && echo "same the repositories' folder $TD/data ($(find "$TD/data" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l) repositories)" || echo "new the repositories' folder $TD/data"
for f in htpasswd:$h_pw tls.pem:$h_pem tls.key:$h_key; do
	n=${f%%:*} want=${f#*:} have=$(s "$TB/$n")
	if [ "$have" = "$want" ]; then echo "same $TB/$n"; elif [ -n "$have" ]; then echo "changed $TB/$n"; else echo "new $TB/$n"; fi
done
have=$(s /etc/systemd/system/$TUNIT.service)
if [ "$have" = "$h_unit" ]; then echo "same the unit $TUNIT.service"; elif [ -n "$have" ]; then echo "changed the unit $TUNIT.service"; else echo "new the unit $TUNIT.service, serving https on port $PORT"; fi
[ "$(systemctl is-enabled $TUNIT 2>/dev/null)" = enabled ] && echo "same the unit is enabled, so it starts at boot" || echo "new the unit enabled, so it starts at boot"
[ "$active" = active ] && echo "same the unit is running" || echo "new the unit started"
EOF
	} | onT 2>&1) || die "the target machine does not answer over ssh with sudo -n; nothing was changed"
	case $insp in *"refuse "*) die "$(printf '%s\n' "$insp" | sed -n 's/^refuse //p' | head -1); nothing was changed" ;; esac
	printf '%s\n' "$insp" | grep -E '^(same|new|changed) ' >/dev/null || die "the target machine's answer did not read: $(printf '%s' "$insp" | tail -3); nothing was changed"
	say "   folder on this laptop: $DIR$made; the target's name in its certificate: $NAME ($san), port $PORT"
	printf '%s\n' "$insp" | sed 's/^/   /'
	if printf '%s\n' "$insp" | grep -qE '^(new|changed) '; then
		say "== target up: the changes above (new, changed) will be made on the target machine"
		confirm
		local restart=0
		printf '%s\n' "$insp" | grep -qE '^(new|changed) (rest-server|/opt|the unit [^e])' && restart=1
		# The files go through ssh on stdin, to a folder only root reads, then into place.
		local stage=/root/.nextgen-backup-target-stage
		ssh "${SSHO[@]}" "$BAK_TARGET_SSH" "sudo -n sh -c 'rm -rf $stage && mkdir -m 700 $stage'" </dev/null || die "the target machine: making the staging folder; nothing was changed"
		for f in htpasswd:htpasswd server.pem:tls.pem server.key:tls.key; do
			ssh "${SSHO[@]}" "$BAK_TARGET_SSH" "sudo -n install -m 600 /dev/stdin $stage/${f#*:}" <"$DIR/${f%%:*}" || die "the target machine: copying ${f#*:} to the staging folder (nothing else was changed; $stage holds the copies)"
		done
		printf '%s' "$unit" | ssh "${SSHO[@]}" "$BAK_TARGET_SSH" "sudo -n install -m 600 /dev/stdin $stage/unit" || die "the target machine: copying the unit"
		local out
		out=$({
			vars TB TD TUNIT TGROUP RS_VER RS_SHA stage restart
			cat <<'EOF'
set -eu
# rest-server first: a download that fails or does not check changes nothing else.
v=$("$TB/rest-server" --version 2>/dev/null | head -1 || true)
case $v in *"$RS_VER"*) ;; *)
	t=$(mktemp -d)
	curl -fsSL -o "$t/rs.tgz" "https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_amd64.tar.gz" || { echo "fail the download of rest-server $RS_VER"; rm -rf "$t" "$stage"; exit 1; }
	[ "$(sha256sum "$t/rs.tgz" | cut -d' ' -f1)" = "$RS_SHA" ] || { echo "fail rest-server's tarball does not have the pinned SHA-256"; rm -rf "$t" "$stage"; exit 1; }
	tar -xzf "$t/rs.tgz" -C "$t"
	install -d -m 755 "$TB"
	install -m 755 "$t/rest-server_${RS_VER}_linux_amd64/rest-server" "$TB/rest-server.new" && mv -f "$TB/rest-server.new" "$TB/rest-server"
	rm -rf "$t"
	echo "done rest-server $RS_VER installed"
	;;
esac
id -u $TGROUP >/dev/null 2>&1 || { useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin $TGROUP; echo "done the system user $TGROUP"; }
install -d -m 750 -o $TGROUP -g $TGROUP "$TD" "$TD/data"
install -d -m 755 "$TB"
for n in htpasswd tls.pem tls.key; do
	if ! cmp -s "$stage/$n" "$TB/$n"; then install -m 640 -o root -g $TGROUP "$stage/$n" "$TB/$n.new" && mv -f "$TB/$n.new" "$TB/$n"; echo "done $TB/$n"; fi
done
if ! cmp -s "$stage/unit" /etc/systemd/system/$TUNIT.service; then
	install -m 644 "$stage/unit" /etc/systemd/system/$TUNIT.service
	systemctl daemon-reload
	echo "done the unit $TUNIT.service"
fi
rm -rf "$stage"
[ "$(systemctl is-enabled $TUNIT 2>/dev/null)" = enabled ] || { systemctl enable $TUNIT >/dev/null 2>&1; echo "done the unit enabled"; }
if [ "$restart" = 1 ] && [ "$(systemctl is-active $TUNIT)" = active ]; then systemctl restart $TUNIT; echo "done the unit restarted, to read the new files"; fi
[ "$(systemctl is-active $TUNIT)" = active ] || { systemctl start $TUNIT; echo "done the unit started"; }
EOF
		} | onT 2>&1)
		local rc=$?
		printf '%s\n' "$out" | sed 's/^/   /'
		[ "$rc" = 0 ] || die "on the target machine (above); what is marked done was made"
	else
		say "== target up: nothing to change on the target machine"
	fi

	# The proof, every run: https with the authority, no answer without the credential, and a
	# delete with the cluster's credential refused.
	local proof
	proof=$({
		vars NAME PORT RUSER TUNIT
		printf 'CA=%q\n' "$(cat "$DIR/ca.pem")"
		printf 'CRED_B64=%q\n' "$(base64 <"$DIR/credential" | tr -d '\n')"
		cat <<'EOF'
set -u
cred=$(printf '%s' "$CRED_B64" | base64 -d | tr -d '\n')
url=https://$NAME:$PORT
res=(--resolve "$NAME:$PORT:127.0.0.1")
for i in $(seq 50); do curl -s -o /dev/null --cacert <(printf '%s\n' "$CA") "${res[@]}" "$url/" && break; sleep 0.2; done
a=$(curl -s -o /dev/null -w '%{http_code}' --cacert <(printf '%s\n' "$CA") "${res[@]}" "$url/$RUSER/")
b=$(printf 'user = "%s"\n' "$cred" | curl -s -o /dev/null -w '%{http_code}' -K - --cacert <(printf '%s\n' "$CA") "${res[@]}" -X DELETE "$url/$RUSER/nextgen-delete-probe/config")
c=$(printf 'user = "%s"\n' "$cred" | curl -s -o /dev/null -w '%{http_code}' -K - --cacert <(printf '%s\n' "$CA") "${res[@]}" "$url/someone-else/")
echo "noauth=$a delete=$b other=$c active=$(systemctl is-active $TUNIT) enabled=$(systemctl is-enabled $TUNIT)"
EOF
	} | onT 2>&1)
	case $proof in *"noauth=401 delete=403 "*"active=active enabled=enabled"*) ;; *) die "the target does not answer as it should: $proof (want noauth=401 delete=403, active, enabled)" ;; esac
	say "PASS target up: rest-server $RS_VER answers https on port $PORT under the target's authority as $NAME; without the credential 401, a delete with the credential 403 (append-only), another user's path $(printf '%s' "$proof" | sed -n 's/.*other=\([0-9]*\).*/\1/p') (private repositories); the unit is enabled and running"
}

# ======================================================================================
# The install's half of enable and check share these helpers, sent at the top of each script.
IHELP='set -u
nx() { /usr/local/bin/nextgen "$@" 2>&1; }
KEY=$(sed -n "s/^NEXTGEN_SECRET_KEY=//p" /etc/nextgen/server.env 2>/dev/null | tail -1); KEY=${KEY:-/etc/nextgen/secrets.key}
field() { nx get "$1" "$2" --tenant "$3" --field "$4" | sed "s/^\"\(.*\)\"$/\1/"; }
# tenants: every tenant path below the root, and the root.
tenants() {
	local queue=root t n
	echo root
	while [ -n "$queue" ]; do
		t=${queue%% *}; [ "$queue" = "$t" ] && queue="" || queue=${queue#* }
		for n in $(nx list tenant --tenant "$t" | awk "\$1 != \"root\" && NF { print \$1 }"); do echo "$t/$n"; queue="${queue:+$queue }$t/$n"; done
	done
}
# diag NAME TENANT CODE: "open ID FACTS" of an open diagnosis with that code on NAME, or "none".
diag() {
	local id out r
	for id in $(nx list diagnosis --tenant "$2" | awk -v n="$1" "\$1 == n { print \$2 }"); do
		out=$(nx get --id "$id")
		r=$(printf "%s\n" "$out" | python3 -I -c "import json, re, sys
f = {}
for line in sys.stdin:
    m = re.match(r\"^\s+\d+ (\S+)\s+(.*)$\", line)
    if m:
        v = m.group(2).strip()
        f[m.group(1)] = json.loads(v) if v.startswith(\"\\\"\") or v.startswith(\"{\") else v
if f.get(\"code\") == sys.argv[1] and f.get(\"state\") == \"open\":
    print(\"open\", sys.argv[2], json.dumps(f.get(\"facts\", \"\")))" "$3" "$id")
		[ -n "$r" ] && { printf "%s\n" "$r"; return 0; }
	done
	echo none
}
'

enable_base() {
	need_machines install
	need_dir
	local ca cred_sha ca_sha
	ca=$(cat "$DIR/ca.pem") cred_sha=$(sha "$DIR/credential") ca_sha=$(sha "$DIR/ca.pem")
	say "== enable: reading the install's machine"
	local insp
	insp=$({
		printf '%s' "$IHELP"
		vars NAME PORT ADDRESS STORE_REPO cred_sha ca_sha RMIN SECRET STATE
		printf 'CA=%q\n' "$ca"
		cat <<'EOF'
[ -f /etc/nextgen/server.env ] && [ -x /usr/local/bin/nextgen ] || { echo "refuse no install here (/etc/nextgen/server.env, /usr/local/bin/nextgen)"; exit 0; }
nx status >/dev/null || { echo "refuse the server does not answer nextgen status: $(nx status | tail -1)"; exit 0; }
[ -r "$KEY" ] || { echo "refuse the root key $KEY is not readable"; exit 0; }
code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 --cacert <(printf '%s\n' "$CA") "https://$NAME:$PORT/" 2>/dev/null)
case $code in 401 | 404 | 405) echo "same the target answers https from here, under its authority, as $NAME (HTTP $code without the credential)" ;;
*) echo "refuse the target does not answer from this machine as https://$NAME:$PORT/ under its authority (curl: ${code:-none}); is the name resolved here, the port open, the unit running?"; exit 0 ;; esac
rv=$({ restic version 2>/dev/null || true; } | awk '$1 == "restic" { sub(/^v/, "", $2); print $2 }')
if [ -n "$rv" ]; then
	[ "$(printf '%s\n%s\n' "$RMIN" "$rv" | sort -V | head -1)" = "$RMIN" ] || { echo "refuse restic $rv is older than $RMIN, the lowest this build runs"; exit 0; }
	echo "same restic $rv"
else
	cand=$(apt-cache policy restic 2>/dev/null | awk '$1 == "Candidate:" { print $2 }')
	case $cand in "" | "(none)") echo "refuse restic is not installed and the distribution offers none (apt-cache policy restic)"; exit 0 ;; esac
	cv=$(printf '%s' "$cand" | sed 's/^[0-9]*://; s/[-+~].*//')
	[ "$(printf '%s\n%s\n' "$RMIN" "$cv" | sort -V | head -1)" = "$RMIN" ] || { echo "refuse the distribution offers restic $cand, older than $RMIN"; exit 0; }
	echo "new restic $cand from the distribution (apt-get install restic)"
fi
s() { [ -f "$1" ] && sha256sum "$1" | cut -c1-64; }
h=$(s /etc/nextgen/backup.cred); if [ "$h" = "$cred_sha" ]; then echo "same /etc/nextgen/backup.cred"; elif [ -n "$h" ]; then echo "changed /etc/nextgen/backup.cred (mode 0600): another credential is there now"; else echo "new /etc/nextgen/backup.cred (mode 0600), the credential the store's backup writes with"; fi
h=$(s /etc/nextgen/backup-ca.pem); if [ "$h" = "$ca_sha" ]; then echo "same /etc/nextgen/backup-ca.pem"; elif [ -n "$h" ]; then echo "changed /etc/nextgen/backup-ca.pem"; else echo "new /etc/nextgen/backup-ca.pem, the target's authority"; fi
for kv in NEXTGEN_BACKUP_REPO=$STORE_REPO NEXTGEN_BACKUP_CREDENTIAL=/etc/nextgen/backup.cred NEXTGEN_BACKUP_CA=/etc/nextgen/backup-ca.pem; do
	k=${kv%%=*} v=${kv#*=} have=$(sed -n "s/^$k=//p" /etc/nextgen/backup.env 2>/dev/null | tail -1)
	if [ "$have" = "$v" ]; then echo "same backup.env $k"; elif [ -n "$have" ]; then echo "changed backup.env $k: $have -> $v"; else echo "new backup.env $k=$v"; fi
done
t=$(sed -n 's/^NEXTGEN_BACKUP_TARGET=//p' /etc/nextgen/backup.env 2>/dev/null | tail -1)
echo "info backup.env keeps its other lines; NEXTGEN_BACKUP_TARGET (a folder) is ${t:-empty} and stays so"
[ "$(systemctl is-enabled nextgen-backup.timer 2>/dev/null)" = enabled ] || { echo "refuse nextgen-backup.timer is not enabled: this install is not one install.sh made"; exit 0; }
# The secret: this script's own when the state file names its version and the credential's hash.
show=$(nx secret show $SECRET --tenant root)
if printf '%s' "$show" | grep -q "^secret root/$SECRET "; then
	ver=$(printf '%s\n' "$show" | sed -n 's/.* latest: v\([0-9]*\) .*/\1/p' | head -1)
	if [ -f "$STATE" ] && grep -qx "secret_version=$ver" "$STATE" && grep -qx "credential_sha256=$cred_sha" "$STATE"; then echo "same the secret $SECRET in root (version $ver, set by this script with this credential)"
	else echo "refuse the secret $SECRET in root exists (version ${ver:-?}) and this script did not set it with this credential: it is not replaced. Look at it with nextgen secret show $SECRET --tenant root"; exit 0; fi
else echo "new the secret $SECRET in root: username and password, from the credential"; fi
# The target.
if nx get backup_target default --tenant root >/dev/null; then
	a=$(field backup_target default root address)
	[ "$a" = "$ADDRESS" ] || { echo "refuse a backup target is declared already, at $a: changing a target is a decision of its own, not this script's"; exit 0; }
	echo "same the backup_target default in root, at $ADDRESS (its fields are checked by plan below)"
else
	echo "new the backup_target default in root, at $ADDRESS, the authority from the folder, the credential the secret $SECRET"
fi
ok=$(python3 -I -c 'import json; d = json.load(open("/var/lib/nextgen/server/backup.last")); print("ok" if d.get("ok") else "not ok: " + (d.get("error") or "")[:200], d.get("good_time") or "never")' 2>/dev/null)
echo "info the store's backup.last: ${ok:-none}"
# What declaring the target starts: every volume that does not say backup: off.
for t in $(tenants); do
	for v in $(nx list volume --tenant "$t" | awk 'NF { print $1 }'); do
		b=$(field volume "$v" "$t" backup) e=$(field volume "$v" "$t" backup_every) c=$(field volume "$v" "$t" class)
		echo "vol ${t#root/}/$v class=$c backup=$b every_ms=$e"
	done
done
EOF
	} | onI 2>&1) || die "the install's machine does not answer over ssh with sudo -n; nothing was changed"
	case $insp in *"refuse "*) die "$(printf '%s\n' "$insp" | sed -n 's/^refuse //p' | head -1); nothing was changed" ;; esac
	printf '%s\n' "$insp" | grep -qE '^(same|new|changed) ' || die "the install's answer did not read: $(printf '%s' "$insp" | tail -3); nothing was changed"
	printf '%s\n' "$insp" | grep -E '^(same|new|changed|info) ' | sed 's/^/   /'
	local vols on=0 off=0
	vols=$(printf '%s\n' "$insp" | sed -n 's/^vol //p')
	if printf '%s\n' "$insp" | grep -q '^new the backup_target'; then
		say "   declaring the target starts backups of every volume that does not say backup: off, at once and then at its own period:"
	else
		say "   the volumes, as they are backed up to the target:"
	fi
	while read -r v c b e; do
		[ -n "$v" ] || continue
		e=${e#every_ms=} b=${b#backup=} c=${c#class=}
		if [ "$b" = off ]; then off=$((off + 1)); say "     $v: says backup: off, not backed up"
		elif [ "$c" != pinned ]; then say "     $v: class $c has no way to be backed up yet"
		else on=$((on + 1)); say "     $v: every $(every "$e")"; fi
	done <<<"$vols"
	say "     ($on backed up, $off say backup: off)"

	# The changeset of the target, kept in DIR (kept copies it into the declarations).
	python3 -I - "$DIR/root.backup-target.json" "$ADDRESS" "$DIR/ca.pem" "$SECRET" <<'PY' || die "writing the target's declaration"
import json, sys
out, address, ca, secret = sys.argv[1:5]
json.dump({"changes": [{"op": "put", "kind": "backup_target", "name": "default",
    "fields": {"protocol": "restic-rest", "address": address, "credential": secret, "ca": open(ca).read()}}]}, open(out, "w"), indent=1)
PY
	chmod 600 "$DIR/root.backup-target.json"

	if printf '%s\n' "$insp" | grep -qE '^(new|changed) '; then
		say "== enable: the changes above (new, changed) will be made on the install's machine; no workload, server or agent is restarted"
		confirm
	else
		say "== enable: nothing new to change on the install's machine; the target's plan is still read"
	fi
	# The files: credential and authority, only where they differ.
	if printf '%s\n' "$insp" | grep -qE '^(new|changed) /etc/nextgen/backup.cred'; then putI /etc/nextgen/backup.cred 600 <"$DIR/credential" || die "copying the credential"; say "   done /etc/nextgen/backup.cred"; fi
	if printf '%s\n' "$insp" | grep -qE '^(new|changed) /etc/nextgen/backup-ca.pem'; then putI /etc/nextgen/backup-ca.pem 644 <"$DIR/ca.pem" || die "copying the authority"; say "   done /etc/nextgen/backup-ca.pem"; fi
	local out rc
	out=$({
		printf '%s' "$IHELP"
		vars STORE_REPO SECRET STATE cred_sha
		printf 'CS=%q\n' "$(cat "$DIR/root.backup-target.json")"
		printf 'DO_RESTIC=%q DO_ENV=%q DO_SECRET=%q DO_TARGET=%q\n' \
			"$(printf '%s\n' "$insp" | grep -c '^new restic')" "$(printf '%s\n' "$insp" | grep -cE '^(new|changed) backup.env')" \
			"$(printf '%s\n' "$insp" | grep -c "^new the secret")" "$(printf '%s\n' "$insp" | grep -c '^new the backup_target')"
		cat <<'EOF'
set -u
if [ "$DO_RESTIC" != 0 ]; then
	DEBIAN_FRONTEND=noninteractive apt-get install -y -q restic >/dev/null 2>&1 || { echo "fail apt-get install restic"; exit 1; }
	echo "done restic $(restic version | awk '{ print $2 }') from the distribution"
fi
if [ "$DO_ENV" != 0 ]; then
	f=/etc/nextgen/backup.env
	[ -f $f ] || (umask 077 && : >$f)
	cp -p $f $f.before-backup-target
	python3 -I - $f "$STORE_REPO" <<'PY'
import os, sys
f, repo = sys.argv[1], sys.argv[2]
want = {"NEXTGEN_BACKUP_REPO": repo, "NEXTGEN_BACKUP_CREDENTIAL": "/etc/nextgen/backup.cred", "NEXTGEN_BACKUP_CA": "/etc/nextgen/backup-ca.pem"}
lines, seen = [], set()
for l in open(f).read().splitlines():
    k = l.split("=", 1)[0]
    if k in want:
        if k in seen:
            continue
        l = k + "=" + want[k]
        seen.add(k)
    lines.append(l)
for k, v in want.items():
    if k not in seen:
        lines.append(k + "=" + v)
tmp = f + ".new"
with open(tmp, "w") as fh:
    fh.write("\n".join(lines) + "\n")
os.chmod(tmp, 0o600)
os.replace(tmp, f)
PY
	echo "done /etc/nextgen/backup.env (the file before is kept as backup.env.before-backup-target)"
fi
if [ "$DO_SECRET" != 0 ]; then
	t=$(mktemp -d /run/nextgen-bt.XXXXXX)
	cut -d: -f1 /etc/nextgen/backup.cred | tr -d '\n' >$t/u
	cut -d: -f2- /etc/nextgen/backup.cred | tr -d '\n' >$t/p
	o=$(nx secret set $SECRET username=@$t/u password=@$t/p --tenant root); rc=$?
	rm -rf $t
	[ $rc = 0 ] || { echo "fail secret set: $(printf '%s' "$o" | tail -1)"; exit 1; }
	ver=$(nx secret show $SECRET --tenant root | sed -n 's/.* latest: v\([0-9]*\) .*/\1/p' | head -1)
	(umask 077 && printf 'secret_version=%s\ncredential_sha256=%s\n' "$ver" "$cred_sha" >$STATE)
	echo "done the secret $SECRET in root, version $ver (its values not printed)"
fi
# The store's own backup, once, now, so the target holds a good one before it is declared.
if [ "$DO_ENV" != 0 ] || [ "$DO_TARGET" != 0 ]; then
	systemctl start nextgen-backup.service; rc=$?
	ok=$(python3 -I -c 'import json; d = json.load(open("/var/lib/nextgen/server/backup.last")); print("ok" if d.get("ok") else "not ok: " + (d.get("error") or "")[:300])' 2>/dev/null)
	[ $rc = 0 ] && [ "$ok" = ok ] || { echo "fail the store's backup did not reach the target (unit exit $rc; backup.last: ${ok:-none}); journalctl -u nextgen-backup.service says why. The target is not declared."; exit 1; }
	echo "done one run of the store's own backup: at the target ($(journalctl -u nextgen-backup.service -n 30 --no-pager -o cat | grep -m1 -o 'tagged store [0-9a-f-]*' || echo 'pushed'))"
fi
# The target, through plan then apply; a second run's plan says unchanged.
p=$(nx plan -f <(printf '%s' "$CS") --tenant root); rc=$?
printf '%s\n' "$p" | sed 's/^/plan /'
[ $rc = 0 ] || { echo "fail the plan of the target was refused"; exit 1; }
if printf '%s\n' "$p" | grep -q '^= backup_target default .*(unchanged)'; then echo "same the backup_target default: the plan says unchanged"; exit 0; fi
printf '%s\n' "$p" | grep -E '^[+~-] ' | grep -vq ' backup_target default' && { echo "fail the plan names another object than the backup_target"; exit 1; }
[ "$DO_TARGET" != 0 ] || { echo "fail the backup_target is declared already and the plan would change it: not applied (above)"; exit 1; }
o=$(nx apply -f <(printf '%s' "$CS") --tenant root --no-wait); rc=$?
printf '%s\n' "$o" | sed 's/^/apply /'
[ $rc = 0 ] || { echo "fail the apply of the target"; exit 1; }
echo "done the backup_target default in root"
EOF
	} | onI 2>&1)
	rc=$?
	printf '%s\n' "$out" | sed 's/^/   /'
	[ "$rc" = 0 ] || die "on the install's machine (above); what is marked done was made"
	say "   to set a volume's period, one change each (enable --volume makes it, through plan and apply):"
	while read -r v c b e; do
		[ -n "$v" ] || continue
		e=${e#every_ms=} b=${b#backup=} c=${c#class=}
		[ "$b" = on ] && [ "$c" = pinned ] && say "     backup-target.sh enable --dir DIR --volume root/$v --every DURATION    # backup_every: $(every "$e") -> DURATION"
	done <<<"$vols"
	say "PASS enable: the store's own backup goes to $STORE_REPO and the backup_target default is declared at $ADDRESS; $on volumes backed up, $off say backup: off; this script restarted no unit and no workload"
}

# every MS: a period in ms as the shortest whole unit, as plan prints it.
every() { awk -v m="$1" 'BEGIN { if (m > 0 && m % 3600000 == 0) printf "%dh", m / 3600000; else if (m > 0 && m % 60000 == 0) printf "%dm", m / 60000; else printf "%gs", m / 1000 }'; }

enable_volume() {
	need_machines install
	need_dir
	case $VOLUME in root/*/* | root/*) ;; *) die "--volume TENANT/NAME, the tenant as a path from root (root/home/pg-data); nothing was changed" ;; esac
	local T=${VOLUME%/*} V=${VOLUME##*/}
	[ -n "$EVERY" ] || die "--every DURATION (1m at least, as backup_every allows); nothing was changed"
	printf '%s' "$EVERY" | grep -Eq '^[0-9]+(s|m|h|d)$' || die "--every $EVERY: a whole number and s, m, h or d; nothing was changed"
	say "== enable --volume $VOLUME --every $EVERY: reading the install's machine"
	local out rc
	out=$({
		printf '%s' "$IHELP"
		vars T V EVERY YES ADDRESS
		cat <<'EOF'
set -u
a=$(field backup_target default root address)
[ "$a" = "$ADDRESS" ] || { echo "refuse the backup_target default is not declared at $ADDRESS (it says: ${a:-none}): run enable first"; exit 0; }
g=$(nx get volume "$V" --tenant "$T") || { echo "refuse no volume $V in $T: $(printf '%s' "$g" | tail -1)"; exit 0; }
rev0=$(field volume "$V" "$T" rev)
# Every field as it is, read from the store; only backup_every changes.
cs=$(printf '%s\n' "$g" | python3 -I -c 'import json, re, sys
name, every = sys.argv[1], sys.argv[2]
fields, on = {}, False
for line in sys.stdin:
    if line.strip() == "fields":
        on = True
        continue
    m = re.match(r"^\s+\d+ (\S+)\s+(.*)$", line) if on else None
    if m:
        fields[m.group(1)] = json.loads(m.group(2))
if not fields:
    sys.exit("no fields read")
if fields.get("backup") == "off":
    print("OFF")
    sys.exit(0)
fields["backup_every"] = every
print(json.dumps({"changes": [{"op": "put", "kind": "volume", "name": name, "fields": fields}]}))' "$V" "$EVERY") || { echo "refuse the volume's fields did not read"; exit 0; }
[ "$cs" = OFF ] && { echo "refuse volume $V in $T says backup: off; turning it on is a change to its declarations, not this script's"; exit 0; }
p=$(nx plan -f <(printf '%s' "$cs") --tenant "$T"); rc=$?
printf '%s\n' "$p" | sed 's/^/plan /'
[ $rc = 0 ] || { echo "refuse the plan was refused"; exit 0; }
if printf '%s\n' "$p" | grep -q "^= volume $V .*(unchanged)"; then echo "same backup_every is $EVERY already: nothing to change"; exit 0; fi
objs=$(printf '%s\n' "$p" | grep -cE '^[+~=-] ')
mine=$(printf '%s\n' "$p" | grep -cE "^~ volume $V ")
flds=$(printf '%s\n' "$p" | grep -cE '^    [a-z_]+ \(field [0-9]+\)')
bef=$(printf '%s\n' "$p" | grep -cE '^    backup_every \(field [0-9]+\): [0-9]+ -> [0-9]+$')
bad=$(printf '%s\n' "$p" | grep -iE 'restart|replace|derives|stops|starts|holds|warning\[|error\[' | head -3)
[ "$objs" = 1 ] && [ "$mine" = 1 ] && [ "$flds" = 1 ] && [ "$bef" = 1 ] && [ -z "$bad" ] ||
	{ echo "refuse the plan changes more than backup_every on volume $V, or says a workload restarts (objects $objs, this volume $mine, fields $flds, backup_every $bef; ${bad:-no restart line}): not applied"; exit 0; }
# Who mounts it, and each one's instance and generation now.
ws=$(nx referrers volume "$V" --tenant "$T" | awk '$1 == "workload" { print $2 }' | sort -u | tr '\n' ' ')
inst() { for w in $ws; do printf '%s=%s/%s ' "$w" "$(nx view workload "$w" --tenant "$T" --field instance.id)" "$(nx view workload "$w" --tenant "$T" --field instance.generation)"; done; }
i0=$(inst)
echo "mounts ${ws:-no workload}: ${i0:-}"
echo "ready rev=$rev0"
[ "$YES" = 1 ] || exit 0
[ "$(field volume "$V" "$T" rev)" = "$rev0" ] || { echo "fail volume $V changed since the plan was read: nothing applied; run again"; exit 1; }
o=$(nx apply -f <(printf '%s' "$cs") --tenant "$T" --no-wait); rc=$?
printf '%s\n' "$o" | sed 's/^/apply /'
[ $rc = 0 ] || { echo "fail the apply"; exit 1; }
now=$(field volume "$V" "$T" backup_every)
sleep 15
i1=$(inst)
echo "done backup_every of $V is now $now ms"
if [ "$i0" = "$i1" ]; then echo "kept every workload that mounts it kept its instance and generation, 15 s after: ${i1:-none}"; else echo "restarted a workload that mounts it started again: before $i0, after $i1"; exit 1; fi
EOF
	} | onI 2>&1)
	rc=$?
	printf '%s\n' "$out" | grep -E '^(plan|apply) ' | sed 's/^/   /'
	case $out in *"refuse "*) die "$(printf '%s\n' "$out" | sed -n 's/^refuse //p' | head -1); nothing was changed" ;; esac
	if printf '%s\n' "$out" | grep -q '^same '; then
		say "   $(printf '%s\n' "$out" | sed -n 's/^same //p')"
		say "PASS enable --volume: $VOLUME is backed up every $EVERY already; nothing was changed"
		return 0
	fi
	[ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q '^ready ' || die "the install's answer did not read: $(printf '%s' "$out" | tail -3); nothing was changed"
	say "   $(printf '%s\n' "$out" | sed -n 's/^mounts //p' | sed 's/^/mounted by /')"
	if [ "$YES" != 1 ]; then
		say "== enable --volume: the plan above changes backup_every of $VOLUME and nothing else; no workload restarts (the field is live)"
		confirm
		YES=1 enable_volume
		return $?
	fi
	printf '%s\n' "$out" | grep -E '^(done|kept|restarted|fail) ' | sed 's/^/   /'
	printf '%s\n' "$out" | grep -q '^kept ' || die "the change was applied, and: $(printf '%s\n' "$out" | grep -E '^(fail|restarted) ' | head -1)"
	say "PASS enable --volume: $VOLUME is backed up every $EVERY; the plan changed backup_every alone, and every workload that mounts it kept its instance"
}

# ======================================================================================
check() {
	need_machines install
	need_dir
	case $VOLUME in root/*) ;; *) die "--volume TENANT/NAME, the tenant as a path from root" ;; esac
	local T=${VOLUME%/*} V=${VOLUME##*/}
	local REPO=$ADDRESS/${T//\//.}.$V
	say "== check $VOLUME: reading the install's machine and the target, changing nothing"
	local out rc
	out=$({
		printf '%s' "$IHELP"
		vars T V REPO STORE_REPO ADDRESS VOLUME
		printf 'COMPARE_PY=%q\n' "$COMPARE_PY"
		cat <<'EOF'
set -u
f=0
bad() { echo "FAILED $*"; f=$((f + 1)); }
self=$(field tenant root root id)
[ -n "$self" ] || { echo "FAILED this store's identity did not read"; exit 1; }
a=$(field backup_target default root address)
[ "$a" = "$ADDRESS" ] || bad "the backup_target default is not at $ADDRESS (it says: ${a:-none})"
W=$(mktemp -d /var/tmp/nextgen-backup-check.XXXXXX)
trap 'rm -rf "$W"' EXIT
args=(--credential /etc/nextgen/backup.cred --secret-key "$KEY" --cacert /etc/nextgen/backup-ca.pem --cache "$W/cache")
l=$(nx backup list --repo "store=$STORE_REPO" --repo "$VOLUME=$REPO" "${args[@]}")
printf '%s\n' "$l" | grep -E "^(the store's own|volume )" | sed 's/^/list /'
# newest LABEL: "ID8 TIME TAGS" of the newest backup in that repository.
newest() { printf '%s\n' "$l" | awk -v r="$1" 'index($0, r ": ") == 1 { on = 1; split($0, a, "the newest "); split(a[2], b, " "); id = b[1]; t = b[3]; sub(/,$/, "", t); next } on && /^  / { if ($1 == id) { tags = $NF; sub(/^tags=/, "", tags) } next } { on = 0 } END { if (id) print id, t, tags }'; }
read -r sid st stags <<<"$(newest "the store's own")"
read -r vid vt vtags <<<"$(newest "volume $VOLUME")"
case ",$stags," in *",store=$self,"*) echo "ok the store's newest backup $sid, taken $st, is at the target, tagged this store" ;; *) if [ -z "$sid" ]; then bad "the target listed no backup of the store"; else bad "the store's newest backup at the target is $sid, tagged ${stags:-nothing}, not this store ($self)"; fi ;; esac
case ",$vtags," in *",store=$self,"*) echo "ok $VOLUME's newest backup $vid, taken $vt, is at the target, tagged this store" ;; *) if [ -z "$vid" ]; then bad "the target listed no backup of $VOLUME"; else bad "$VOLUME's newest backup at the target is $vid, tagged ${vtags:-nothing}, not this store"; fi ;; esac
n=$(field volume_backup "$V" "$T" newest)
# The row may lag the target by the run that has just ended (the node reports it after the push):
# a row naming another backup the target lists of this volume is said, not failed.
inlist=$(printf '%s\n' "$l" | awk -v r="volume $VOLUME: " -v n="${n:0:8}" 'index($0, r) == 1 { on = 1; next } on && /^  / { if (n != "" && $1 == n) print "yes"; next } { on = 0 }')
case $n in
"$vid"*) [ -n "$vid" ] && echo "ok get volume_backup $V names the same newest backup" ;;
*) if [ "$inlist" = yes ]; then echo "ok get volume_backup $V names ${n:0:8}, an earlier backup the target lists; the target's newest, $vid, ended since and is not yet recorded"; else bad "get volume_backup $V names ${n:-none}, which the target does not list; the target's newest is ${vid:-none}"; fi ;;
esac
for c in R0307 R0308; do d=$(diag "$V" "$T" $c); case $d in open*) bad "$c is open on volume $V: $d" ;; esac; done
d=$(diag default root R0901); case $d in open*) bad "R0901 is open on the backup target: $d" ;; esac
[ $f = 0 ] && echo "ok R0307 and R0308 are not open on $V, nor R0901 on the target"
ok=$(python3 -I -c 'import json; d = json.load(open("/var/lib/nextgen/server/backup.last")); print("ok" if d.get("ok") else "not ok: " + (d.get("error") or "")[:300])' 2>/dev/null)
[ "$ok" = ok ] && echo "ok the store's backup.last says ok" || bad "the store's backup.last says ${ok:-nothing}"
[ -n "$vid" ] || { echo "FAILED $f checks; no backup of $VOLUME to fetch"; exit 1; }
# The fetch, into this run's folder, and the comparison with the live volume.
vol=$(field volume "$V" "$T" id)
data=/var/lib/nextgen/agent/volumes/$vol/data
[ -d "$data" ] || { bad "the volume's data directory $data is not on this machine"; echo "FAILED $f"; exit 1; }
need=$(du -sk "$data" | cut -f1) free=$(df -Pk /var/tmp | awk 'NR == 2 { print $4 }')
[ "$free" -gt $((need * 12 / 10 + 102400)) ] || { bad "/var/tmp has $free KiB free; the fetch needs about $need KiB and 100 MiB to spare: not fetched"; echo "FAILED $f"; exit 1; }
o=$(nx backup fetch --repo "$VOLUME=$REPO" "${args[@]}" --id "$vid" --to "$W/fetched"); rc=$?
printf '%s\n' "$o" | sed 's/^/fetch /'
[ $rc = 0 ] || { bad "the fetch of $vid"; echo "FAILED $f"; exit 1; }
taken=$(python3 -I -c 'import datetime, sys; print(datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00")).timestamp())' "$vt")
python3 -I -c "$COMPARE_PY" manifest "$W/fetched" >"$W/f.json" && python3 -I -c "$COMPARE_PY" manifest "$data" >"$W/l.json" || { bad "reading the files"; echo "FAILED $f"; exit 1; }
c=$(python3 -I -c "$COMPARE_PY" compare "$W/f.json" "$W/l.json" "$taken"); rc=$?
echo "compare $c"
[ $rc = 0 ] || bad "the fetched backup does not match the live volume"
[ $f = 0 ] && echo "ALLOK" || echo "FAILED $f"
EOF
	} | onI 2>&1)
	rc=$?
	printf '%s\n' "$out" | grep -E '^(list|ok|FAILED|fetch|compare) ' | grep -v '^FAILED [0-9]*$' | sed 's/^/   /'
	printf '%s\n' "$out" | grep -qx ALLOK || die "$(printf '%s\n' "$out" | grep '^FAILED ' | grep -v '^FAILED [0-9]*$' | sed 's/^FAILED //' | awk 'NR > 1 { printf "; " } { printf "%s", $0 }')"
	say "PASS check $VOLUME: the store's and the volume's newest backups are at the target tagged this store, no stale diagnosis is open, and the volume's newest backup fetched back matches the live volume ($(printf '%s\n' "$out" | sed -n 's/^compare ok //p' | cut -d';' -f1-2))"
}

# ======================================================================================
kept() {
	need_machines install
	need_dir
	[ -n "$DECL" ] && [ -d "$DECL" ] || die "--declarations FOLDER: the declarations as saved, a folder on this laptop; nothing was written"
	[ -n "$OUTD" ] || die "--out FOLDER: where the three things go; nothing was written"
	[ -f "$DIR/root.backup-target.json" ] || die "$DIR has no root.backup-target.json: run enable first; nothing was written"
	if [ -e "$OUTD" ]; then
		local other
		other=$(cd "$OUTD" && find . -mindepth 1 ! -path ./declarations ! -path './declarations/*' ! -name recovery.key ! -name target.address ! -name target.ca.pem ! -name target.credential | head -3)
		[ -z "$other" ] || die "$OUTD holds other files ($other): give an empty folder or one only kept wrote; nothing was written"
	fi
	say "== kept: into $OUTD: recovery.key, declarations/ (from $DECL), target.address, target.ca.pem, target.credential; no value is printed"
	confirm
	(umask 077 && mkdir -p "$OUTD" && chmod 700 "$OUTD") || die "making $OUTD"
	local tmp=$OUTD/.recovery.key.new
	(umask 077 && ssh "${SSHO[@]}" "$BAK_INSTALL_SSH" 'sudo -n sh -c '\''k=$(sed -n "s/^NEXTGEN_SECRET_KEY=//p" /etc/nextgen/server.env | tail -1); cat "${k:-/etc/nextgen/secrets.key}"'\''' </dev/null >"$tmp") || { rm -f "$tmp"; die "reading the root key"; }
	local chk
	chk=$(ssh "${SSHO[@]}" "$BAK_INSTALL_SSH" 'sudo -n sh -c '\''k=$(sed -n "s/^NEXTGEN_SECRET_KEY=//p" /etc/nextgen/server.env | tail -1); k=${k:-/etc/nextgen/secrets.key}; sha256sum "$k" | cut -c1-64; /usr/local/bin/nextgen backup key check --secret-key "$k" --dir /var/lib/nextgen/server 2>&1'\''' </dev/null)
	local rsha kid
	rsha=$(printf '%s\n' "$chk" | head -1) kid=$(printf '%s\n' "$chk" | sed -n 's/^key \([0-9a-f]*\).*/\1/p' | head -1)
	[ -n "$kid" ] && [ "$rsha" = "$(sha "$tmp")" ] || { rm -f "$tmp"; die "the key copied does not check: $(printf '%s\n' "$chk" | tail -n +2 | head -2 | tr '\n' ' ')"; }
	mv -f "$tmp" "$OUTD/recovery.key" && chmod 600 "$OUTD/recovery.key"
	rm -rf "$OUTD/declarations" && mkdir -m 700 "$OUTD/declarations" && cp -R "$DECL/." "$OUTD/declarations/" || die "copying the declarations"
	if ! grep -rlq '"backup_target"' "$OUTD/declarations" 2>/dev/null; then
		cp "$DIR/root.backup-target.json" "$OUTD/declarations/root.backup-target.json" || die "copying the target's declaration"
	fi
	printf '%s\n' "$ADDRESS" >"$OUTD/target.address"
	cp "$DIR/ca.pem" "$OUTD/target.ca.pem" && cp "$DIR/credential" "$OUTD/target.credential" || die "copying the target's files"
	find "$OUTD" -type d -exec chmod 700 {} + && find "$OUTD" -type f -exec chmod 600 {} +
	local list
	list=$(cd "$OUTD" && find . -type f | LC_ALL=C sort | tr '\n' ' ')
	say "   key check on the install: $(printf '%s\n' "$chk" | sed -n '2,3p' | cut -c1-160 | tr '\n' ' ')"
	say "PASS kept: $OUTD holds the root key (identifier $kid, the same bytes as the install's, which open its running sealed file), the declarations, and the target's address, authority and credential, each 0600: $list"
}

# ======================================================================================
offline() {
	need_machines install
	[ -n "$KEPTD" ] && [ -f "$KEPTD/recovery.key" ] && [ -f "$KEPTD/target.address" ] || die "--kept FOLDER: what kept wrote"
	case $VOLUME in root/*) ;; *) die "--volume TENANT/NAME, the tenant as a path from root" ;; esac
	local T=${VOLUME%/*} V=${VOLUME##*/} W bin restic addr
	W=$(mktemp -d "${TMPDIR:-/tmp}/backup-target-offline.XXXXXX") || die "a work folder"
	chmod 700 "$W"
	CLEAN=$W
	bin=${NEXTGEN:-}
	if [ -z "$bin" ]; then (cd "$ROOT" && nice -n 19 go build -p 2 -o "$W/nextgen" ./cmd/nextgen) || die "go build"; bin=$W/nextgen; fi
	restic=${RESTIC:-$(command -v restic)}
	[ -x "$restic" ] || die "restic is not on this laptop (RESTIC names it)"
	addr=$(cat "$KEPTD/target.address")
	local args=(--credential "$KEPTD/target.credential" --secret-key "$KEPTD/recovery.key" --cacert "$KEPTD/target.ca.pem" --restic "$restic")
	say "== offline: with only $KEPTD, on this laptop: the store's newest backup and $VOLUME's newest, fetched from the target"
	local o
	o=$("$bin" backup fetch --target "$addr/store" "${args[@]}" --to "$W/store" 2>&1) || die "the store's fetch: $(printf '%s' "$o" | tail -2)"
	printf '%s\n' "$o" | sed 's/^/   /'
	[ -f "$W/store/MANIFEST" ] || [ -n "$(find "$W/store" -name MANIFEST 2>/dev/null | head -1)" ] || die "the store's fetch holds no MANIFEST"
	o=$("$bin" backup list --repo "$VOLUME=$addr/${T//\//.}.$V" "${args[@]}" --cache "$W/cache" 2>&1) || die "the list: $(printf '%s' "$o" | tail -2)"
	local vid vt
	read -r vid vt <<<"$(printf '%s\n' "$o" | sed -n "s|^volume $VOLUME: [0-9]* backups, the newest \([0-9a-f]*\) taken \([^,]*\),.*|\1 \2|p")"
	[ -n "$vid" ] || die "the target lists no backup of $VOLUME: $(printf '%s' "$o" | head -2)"
	o=$("$bin" backup fetch --repo "$VOLUME=$addr/${T//\//.}.$V" "${args[@]}" --cache "$W/cache" --id "$vid" --to "$W/vol" 2>&1) || die "the volume's fetch: $(printf '%s' "$o" | tail -2)"
	printf '%s\n' "$o" | sed 's/^/   /'
	python3 -I -c "$COMPARE_PY" manifest "$W/vol" >"$W/f.json" || die "reading the fetched files"
	# The live volume's manifest, read on the install.
	{
		printf '%s' "$IHELP"
		vars T V
		printf 'COMPARE_PY=%q\n' "$COMPARE_PY"
		printf '%s\n' 'python3 -I -c "$COMPARE_PY" manifest "/var/lib/nextgen/agent/volumes/$(field volume "$V" "$T" id)/data"'
	} | onI >"$W/l.json" 2>"$W/l.err" || die "reading the live volume on the install: $(tail -2 "$W/l.err")"
	local taken c
	taken=$(python3 -I -c 'import datetime, sys; print(datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00")).timestamp())' "$vt")
	c=$(python3 -I -c "$COMPARE_PY" compare "$W/f.json" "$W/l.json" "$taken") || die "the fetched backup does not match the live volume: $c"
	say "PASS offline: with only the kept folder, this laptop fetched the store's newest backup (its MANIFEST there) and $VOLUME's newest, $vid taken $vt, and it matches the live volume (${c#ok })"
}

# selftest: the comparison check and offline rest on, on this laptop alone, with one break: a
# file not written since the backup whose bytes differ must fail it.
selftest() {
	local W r
	W=$(mktemp -d "${TMPDIR:-/tmp}/backup-target-selftest.XXXXXX") || die "a work folder"
	CLEAN=$W
	mkdir -p "$W/live/base" "$W/fetched/base" "$W/empty" "$W/marker"
	printf 'old\n' >"$W/live/base/1" && printf 'wal\n' >"$W/live/wal"
	cp -p "$W/live/base/1" "$W/fetched/base/1" && printf 'wal-at-backup\n' >"$W/fetched/wal" && printf 'x' >"$W/fetched/gone"
	touch -t 202601010000 "$W/live/base/1" "$W/fetched/base/1"
	: >"$W/marker/.nextgen-empty-volume"
	local taken=$(($(date +%s) - 3600))
	for d in live fetched empty marker; do python3 -I -c "$COMPARE_PY" manifest "$W/$d" >"$W/$d.json" || die "manifest $d"; done
	r=$(python3 -I -c "$COMPARE_PY" compare "$W/fetched.json" "$W/live.json" "$taken") || die "an equal file and one written since: $r"
	case $r in "ok 1 files not written since the backup was taken match it by SHA-256 (4 bytes); 1 written since, compared by presence only; 1 in the backup"*) ;; *) die "the comparison said: $r" ;; esac
	say "PASS selftest S.1 a file not written since the backup matches; one written since is counted, not compared; one gone is counted ($r)"
	r=$(python3 -I -c "$COMPARE_PY" compare "$W/marker.json" "$W/empty.json" "$taken") || die "the empty volume: $r"
	say "PASS selftest S.2 a backup of an empty volume matches an empty live volume ($r)"
	printf 'new\n' >"$W/live/base/1" && touch -t 202601010000 "$W/live/base/1"
	python3 -I -c "$COMPARE_PY" manifest "$W/live" >"$W/live.json"
	if r=$(python3 -I -c "$COMPARE_PY" compare "$W/fetched.json" "$W/live.json" "$taken"); then die "the break passed: a file not written since the backup differs and the comparison said: $r"; fi
	case $r in "bad "*"differ: base/1 (differs)"*) ;; *) die "the break failed, but not by naming the file: $r" ;; esac
	say "PASS selftest S.3 (the break) a file not written since the backup whose bytes differ fails the comparison, named ($r)"
	say "PASS selftest: the comparison"
}

case $FORM in
"target up") target_up ;;
selftest) selftest ;;
enable) if [ -n "$VOLUME" ] || [ -n "$EVERY" ]; then enable_volume; else enable_base; fi ;;
check) check ;;
kept) kept ;;
offline) offline ;;
esac
