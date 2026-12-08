chk() { # chk VARIANT "settings" check...
  v=$1; set_=$2; shift 2
  for c in "$@"; do
    n="r-$v-$c"
    grep -q "^$n |" out/quick.txt && continue
    case $c in P_*) ./mkcfgx.sh "$n" $set_ INV=TypeOK PROP=$c ;; *) ./mkcfgx.sh "$n" $set_ INV="'TypeOK $c'" ;; esac
    ./q.sh "$n" ${TO:-150}
  done
}
