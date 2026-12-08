# cowsum.awk : per vcow run, baseline mean (last 20 samples of the qd16 baseline) and the post-snapshot series in 1 s steps
/^chunk/ {print; next}
/iops, clat/ {label=$0; sub(/:.*/,"",label); line=$0; next}
/series:/ { n=split($0,a," "); s=""; m=0; c=0
  for(i=2;i<=n;i++){v[i-1]=a[i]}; cnt=n-1
  if (label ~ /baseline/) { for(i=cnt-19;i<=cnt;i++){m+=v[i];c++}; base=m/c; printf "  %-45s mean(last 5 s)=%d\n", label, base }
  else if (label ~ /after/) { printf "  %-45s 1 s means:", label; for(i=1;i+3<=cnt && i<=40;i+=4){printf " %d", (v[i]+v[i+1]+v[i+2]+v[i+3])/4}; printf "  (%s)\n", substr(line, index(line,":")+1) }
  else printf "  %-45s %s\n", label, substr(line, index(line,":")+1) }
