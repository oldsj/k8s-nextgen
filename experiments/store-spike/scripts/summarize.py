import json, sys
for f in sys.argv[1:]:
    try:
        s = json.load(open(f))
    except Exception as e:
        print(f, "unreadable", e); continue
    print(f"== {f}: why={s['why']} leader={s['was_leader']} leader_changes={s['leader_changes']} term={s['term']} applied={s['applied_index']} dropped={s['dropped_msgs']} big={s['big_msgs']} prop_err={s['propose_errors']}")
    for p in s.get('phases') or []:
        rate = p['applied']/p['t0_span_s'] if p['t0_span_s'] > 0 else 0
        print(f"  {p['phase']:>6} offered={p['offered']} applied={p['applied']} dup={p['dup']} rate~{rate:.0f}/s p50={p['p50_ms']:.1f} p99={p['p99_ms']:.1f} p999={p['p999_ms']:.1f} max={p['max_ms']:.1f}")
    for k, v in s.items():
        if k not in ('phases','member','run','why','sync','driver','leader_changes','term','was_leader','applied_index','dropped_msgs','big_msgs','propose_errors'):
            print(f"  {k}: {v}")
