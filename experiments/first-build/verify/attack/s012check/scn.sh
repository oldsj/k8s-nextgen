# scn.sh: the checker's scenario, in parts. Source after lib.sh; W, D, CLI set; a server runs on D.
IMG=docker.io/library/busybox:1.37
FSCRIPT="web=listen:8080,page=listen:8080,f1=listen:8080,f2=listen:8080,w1=listen:8080,w2=listen:8080,w3=listen:8080,slow=listen:8080,heldv=listen:8080,xb=listen:8080,job=exit:0"
ch() { printf '{"changes":[%s]}' "$1" >"$W/c.json"; }
put() { printf '{"op":"put","kind":"%s","name":"%s","fields":%s}' "$1" "$2" "$3"; }
vf() { nx view workload "$1" --tenant "${3:-a}" --field "$2"; say "$OUT"; }
isv() { [ "$(vf "$1" "$2" "${4:-a}")" = "$3" ]; }
tokens() {
	TOKEN_owner=$("$CLI" token add --file "$W/tokens" --person owner --role admin | tail -1)
	echo "$TOKEN_owner" >"$W/token.owner"
	"$CLI" token add --file "$W/tokens" --person ten --role admin --tenant a | tail -1 >"$W/token.ten"
	"$CLI" token add --file "$W/tokens" --node fake-a | tail -1 >"$W/token.fake-a"
	"$CLI" token add --file "$W/tokens" --node fake-b | tail -1 >"$W/token.fake-b"
}
# base: tenants a and b, secrets, an edge with a sign-in host, a backup target, volumes, workloads.
scn_base() {
	ch "$(put tenant a '{"description":"checker a"}'),$(put tenant b '{"description":"checker b"}')"
	ok apply -f "$W/c.json" --tenant root
	printf 'not-a-real-secret' >"$W/in"; nx secret set app --tenant a <"$W/in"; [ "$CODE" = 0 ] || say "secret app: $OUT"
	printf 'bm90LWEtcmVhbC10c2lnLWtleQ==' >"$W/in"; nx secret set tsig --tenant root <"$W/in"; [ "$CODE" = 0 ] || say "secret tsig: $OUT"
	printf 'nextgen' >"$W/u"; printf 'not-a-real-password' >"$W/p"
	ok secret set backup-target "username=@$W/u" "password=@$W/p" --tenant root
	ch "$(put gateway gw '{"node":"fake-a","address":"192.0.2.10","sign_in_host":"sign-in.d.example.com"}'),$(put domain d '{"domain":"d.example.com","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k"}')"
	ok apply -f "$W/c.json" --tenant root
	ch "$(put backup_target default '{"address":"https://backup.example.com/nextgen","credential":"backup-target"}')"
	ok apply -f "$W/c.json" --tenant root
	# web mounts data and takes a secret; slow mounts slow; heldv mounts hv (held later); page has a members route.
	ch "$(put volume data '{"class":"pinned","size":"64Mi"}'),$(put volume slow '{"class":"pinned","size":"64Mi"}'),$(put volume hv '{"class":"pinned","size":"64Mi"}'),\
$(put workload web '{"image":"'$IMG'","user":"1000","ports":[{"port":8080}],"env":{"MODE":"one"},"secrets":[{"secret":"app","path":"/run/secrets/app"}],"mounts":[{"volume":"data","path":"/data"}]}'),\
$(put workload slow '{"image":"'$IMG'","ports":[{"port":8080}],"mounts":[{"volume":"slow","path":"/slow"}]}'),\
$(put workload heldv '{"image":"'$IMG'","ports":[{"port":8080}],"mounts":[{"volume":"hv","path":"/hv"}]}'),\
$(put workload page '{"image":"'$IMG'","ports":[{"port":8080}],"calls":["web"]}'),\
$(put workload job '{"image":"'$IMG'","user":"1000","lifecycle":"job"}'),\
$(put route page '{"host":"page.d.example.com","to":"page","port":8080,"gateway":"gw"}')"
	ok apply -f "$W/c.json" --tenant a --no-wait
}
# files: two workloads in a sharing one content, one more in b with the same bytes.
scn_files() {
	local shared big
	shared='{"path":"/etc/shared.conf","text":"shared = yes\nthe same bytes in two workloads and two tenants\n"}'
	big=$(python3 -I -c 'print("x" * 1700)')
	ch "$(put workload f1 '{"image":"'$IMG'","ports":[{"port":8080}],"files":['"$shared"',{"path":"/etc/big.txt","text":"'"$big"'","mode":"0440"}]}'),\
$(put workload f2 '{"image":"'$IMG'","ports":[{"port":8080}],"files":['"$shared"',{"path":"/etc/blob","base64":"AAECAwQFBgc="}]}')"
	ok apply -f "$W/c.json" --tenant a --no-wait
	ch "$(put workload xb '{"image":"'$IMG'","ports":[{"port":8080}],"files":['"$shared"']}')"
	ok apply -f "$W/c.json" --tenant b --no-wait
}
# quota: tenant a's files quota set just above what it holds (release 11 only).
scn_quota() {
	ch "$(put tenant a '{"description":"checker a","files":"2Ki"}')"
	ok apply -f "$W/c.json" --tenant root
}
# mem: three workloads with no volume and declared memory, placed by memory across the nodes.
scn_mem() {
	local w m
	for w in w1:512Mi w2:2Gi w3:256Mi; do
		m=${w#*:}; w=${w%%:*}
		ch "$(put workload "$w" '{"image":"'$IMG'","ports":[{"port":8080}],"memory":"'"$m"'"}')"
		ok apply -f "$W/c.json" --tenant a --no-wait
		waitfor 30 isv "$w" instance.state placed || say "$w not placed"
	done
}
# hold: heldv held as recovering.
scn_hold() {
	ch "$(put workload heldv '{"image":"'$IMG'","ports":[{"port":8080}],"mounts":[{"volume":"hv","path":"/hv"}],"hold":"recovering"}')"
	ok apply -f "$W/c.json" --tenant a --no-wait
}
# signin: one sign-in admitted by a code, its code still live.
scn_signin() {
	local c
	c=$(python3 -I -c 'import secrets; a="ABCDEFGHJKMNPQRSTUVWXYZ23456789"; print("".join(secrets.choice(a) for _ in range(8)))')
	nx sign-in admit "$c" --yes
	say "sign-in admit: exit $CODE: $(say "$OUT" | sed "s/$c/CODE/g" | head -3)"
}
# dump OUTDIR [AT]: every object of every kind in root, a and b, as `get --id` prints it.
dump() {
	local o=$1 at=${2:-} t k id
	mkdir -p "$o"
	nx list kind --tenant root
	say "$OUT" | awk '{print $1}' >"$o/_kinds"
	for t in root a b; do
		for k in $(cat "$o/_kinds"); do
			nx list "$k" --tenant "$t" ${at:+--at "$at"}
			[ "$CODE" = 0 ] || { say "list $k $t: $OUT" >>"$o/_errors"; continue; }
			say "$OUT" >"$o/_list.$t.$k"
			for id in $(say "$OUT" | awk '{print $2}'); do
				nx get --id "$id" ${at:+--at "$at"}
				say "$OUT" >"$o/$t.$k.$id"
			done
		done
	done
}
