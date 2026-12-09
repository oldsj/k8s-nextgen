package derive

import (
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strings"
)

// The edge's rules (plans/home-trial.md, "The built-in gateway: the smallest true subset").
// Each contested choice lives in one function here, so that changing it is one edit:
//   - CertificateFor: one certificate per declared domain, naming the domain and its wildcard;
//     the longest domain whose certificate names the host serves it;
//   - Unserved: which who and where values this release serves;
//   - RouteLines: what plan says a route gets, including that no route falls back to the
//     cluster's own authority (CertificateFor finds a domain, or the route is refused).

var hostLabel = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

// ValidHost says whether h is a host a route may name: lower-case DNS labels, at least two,
// 253 bytes at most.
func ValidHost(h string) bool {
	labels := strings.Split(h, ".")
	if len(h) > 253 || len(labels) < 2 {
		return false
	}
	for _, l := range labels {
		if !hostLabel.MatchString(l) {
			return false
		}
	}
	return true
}

// CertNames are the names a domain's shared certificate carries: the domain itself and its
// wildcard, so a route at the domain's own host is covered as well as those one label below.
// The order is sorted ("*" sorts first), as the certificate decision records them.
func CertNames(domain string) []string { return []string{"*." + domain, domain} }

// Covers says whether domain's shared certificate names host: host is the domain, or exactly
// one label below it.
func Covers(domain, host string) bool {
	if host == domain {
		return true
	}
	prefix, ok := strings.CutSuffix(host, "."+domain)
	return ok && prefix != "" && !strings.Contains(prefix, ".")
}

// CertificateFor finds the declared domain whose certificate serves host: the longest domain
// whose certificate names host (covered). When none names it, domain is the longest domain
// host is below, with covered false; "" when no declared domain holds host. A domain declared
// at a served route's host therefore takes the route over, and the node keeps the route on
// the domain it had until the new domain's certificate exists (view.NodeCertificates).
func CertificateFor(host string, domains []string) (domain string, covered bool) {
	var holder string
	for _, d := range domains {
		if Covers(d, host) && len(d) > len(domain) {
			domain = d
		}
		if (host == d || strings.HasSuffix(host, "."+d)) && len(d) > len(holder) {
			holder = d
		}
	}
	if domain != "" {
		return domain, true
	}
	return holder, false
}

// Covering lists the declared domains whose certificate names host, longest first.
func Covering(host string, domains []string) []string {
	var out []string
	for _, d := range domains {
		if Covers(d, host) {
			out = append(out, d)
		}
	}
	slices.SortFunc(out, func(a, b string) int { return len(b) - len(a) })
	return out
}

// Instead suggests a host the wildcard covers, for one it does not: the labels above the
// domain joined by hyphens, or "www" for the domain itself.
func Instead(host, domain string) string {
	prefix := strings.TrimSuffix(strings.TrimSuffix(host, domain), ".")
	if prefix == "" {
		return "www." + domain
	}
	return strings.ReplaceAll(prefix, ".", "-") + "." + domain
}

// Unserved names the first of a route's who and where that this release cannot serve, with
// the ability it needs and the fix. setting is "" when the release serves both. Nothing is
// served with less than the route declares, so plan refuses the route instead.
func Unserved(who, where string) (setting, value, ability, fix string) {
	switch who {
	case "members":
		return "who", who, "sign-in at the gateway and the tenant's member list",
			"set who to public to serve everyone who can reach the gateway's private address; members comes with sign-in"
	case "signed-in":
		return "who", who, "sign-in at the gateway through an identity provider",
			"set who to public to serve everyone who can reach the gateway's private address; signed-in comes with sign-in"
	}
	if where == "internet" {
		return "where", where, "a gateway class that is reachable from the internet",
			"set where to private; the built-in gateway listens on a private address only"
	}
	return "", "", "", ""
}

// RouteLines are what plan prints under a route: the gateway it gets, where it is served, and
// its certificate with that certificate's limits.
func RouteLines(host, gateway string, tenantDefault bool, address, where, domain, object, directory string) []string {
	public := fmt.Sprintf("the names *.%s and %s, not %s, are", domain, domain, host)
	if host == domain {
		public = fmt.Sprintf("the names *.%s and %s are", domain, domain)
	}
	gw := "gateway: " + gateway
	if tenantDefault {
		gw += ", the tenant's default"
	}
	return []string{
		gw,
		fmt.Sprintf("served: https://%s on %s port 443 (%s); port 80 redirects to it", host, address, where),
		fmt.Sprintf("certificate: shared, *.%s of domain %s, issued by DNS challenge from %s", domain, object, directoryHost(directory)),
		fmt.Sprintf("  it names %s itself as well, so a route at the domain's own host is served by it", domain),
		fmt.Sprintf("  its limits: one key for every route under %s; %s public in Certificate Transparency logs; renewed when the issuer's renewal information says, else at two thirds of its life", domain, public),
	}
}

func directoryHost(dir string) string {
	if u, err := url.Parse(dir); err == nil && u.Host != "" {
		return u.Host
	}
	return dir
}

// CertificateUnbuilt names what a route's certificate choice needs that this release does not
// build, or "" for the one built: the domain's shared certificate.
func CertificateUnbuilt(choice string) string {
	switch choice {
	case "own":
		return "a certificate ordered for the route's own hostname"
	case "supplied":
		return "serving a certificate and key kept in a secret"
	case "cluster":
		return "the cluster's own authority"
	}
	return ""
}

// MaxDomainObjectName bounds a domain object's name, so "tls-" and it fit a secret's name.
const MaxDomainObjectName = 59

// CertificateKeySecret is the secret that holds a domain's shared certificate key, in the root
// tenant; AccountKeySecret holds the cluster's ACME account key for one directory.
func CertificateKeySecret(domainObject string) string { return "tls-" + domainObject }

const AccountKeySecret = "acme-account"

// VolumeAbility names what a volume class needs that this release does not build. Pinned
// is the one class built.
func VolumeAbility(class string) string {
	switch class {
	case "portable":
		return "snapshots, clones and moves of a volume"
	case "shared":
		return "attaching storage that lives on another system, such as an NFS export"
	}
	return "a class this release does not know"
}

// PinnedLine is plan's line on a workload that attaches a pinned volume (principle 4): the
// choice says at once that the workload cannot be moved live.
func PinnedLine(volume string, size int64, node string) string {
	where := "its node is chosen at the first placement and then fixed"
	if node != "" {
		where = "it is on node " + node
	}
	return fmt.Sprintf("volume %s is pinned (%s): %s; the workload runs only there and cannot be moved live", volume, mebi(size), where)
}
