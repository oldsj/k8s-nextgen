package admission

import (
	"fmt"
	"net/netip"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// maxOutside bounds a workload's outside list: each entry is a rule in the node's allow set.
const maxOutside = 32

// checkOutside checks each workload's outside field (plans/home-trial.md, C5): every
// destination is a DNS name, an IPv4 prefix or address, or "internet", once per port.
func checkOutside(objs []*pending, add func(kinds.Rejection)) {
	for _, pd := range objs {
		if pd.row.Op == entry.Retire || pd.newKR != nil || pd.kr.Name != "workload" {
			continue
		}
		var outs []view.Outside
		view.FJSON(pd.kr, pd.object(), kinds.WorkloadOutside, &outs)
		bad := func(format string, a ...any) {
			add(kinds.Rejection{Code: kinds.CodeRange, Object: pd.row.Name, Field: "outside", Message: fmt.Sprintf(format, a...)})
		}
		if len(outs) > maxOutside {
			bad("%d destinations; at most %d", len(outs), maxOutside)
		}
		seen := map[string]bool{}
		for _, o := range outs {
			_, dest, err := OutsideDestination(o.Destination)
			if err != nil {
				bad("%s", err)
				continue
			}
			key := fmt.Sprintf("%s:%d", dest, o.Port)
			if seen[key] {
				bad("%s port %d is listed twice", dest, o.Port)
			}
			seen[key] = true
		}
	}
}

// OutsideDestination reads one outside destination: its kind (name, prefix or internet) and
// its canonical form. Plan refuses what it returns an error for, and the node's assignment
// carries the canonical form.
func OutsideDestination(d string) (kind, canon string, err error) {
	d = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(d)), ".")
	if d == "internet" {
		return "internet", d, nil
	}
	if p, perr := parsePrefix(d); perr == nil {
		switch {
		case !p.Addr().Is4():
			return "", "", fmt.Errorf("%s: IPv6 destinations are not built; outside is IPv4 only", d)
		case p.Bits() == 0:
			return "", "", fmt.Errorf("%s: for any public address, write internet; a prefix of 0 would reach private networks too", d)
		case p.Masked() != p:
			return "", "", fmt.Errorf("%s: the address has bits set beyond the prefix; write %s", d, p.Masked())
		}
		for _, r := range refusedPrefixes {
			if r.p.Overlaps(p) {
				return "", "", fmt.Errorf("%s overlaps %s (%s), which an instance never reaches", d, r.p, r.why)
			}
		}
		return "prefix", p.String(), nil
	}
	if strings.HasPrefix(d, "*.") {
		return "", "", fmt.Errorf("%s: wildcard names are not built; list each name", d)
	}
	if !derive.ValidHost(d) {
		return "", "", fmt.Errorf("%q is not a DNS name of two labels or more, an IPv4 prefix or address, or internet", d)
	}
	return "name", d, nil
}

func parsePrefix(d string) (netip.Prefix, error) {
	if strings.Contains(d, "/") {
		return netip.ParsePrefix(d)
	}
	a, err := netip.ParseAddr(d)
	if err != nil {
		return netip.Prefix{}, err
	}
	return netip.PrefixFrom(a, a.BitLen()), nil
}

var refusedPrefixes = []struct {
	p   netip.Prefix
	why string
}{
	{netip.MustParsePrefix("0.0.0.0/8"), "this network"},
	{netip.MustParsePrefix("127.0.0.0/8"), "loopback"},
	{netip.MustParsePrefix("169.254.0.0/16"), "link-local, where cloud metadata services listen"},
	{netip.MustParsePrefix("224.0.0.0/4"), "multicast"},
	{netip.MustParsePrefix("240.0.0.0/4"), "reserved and broadcast"},
}
