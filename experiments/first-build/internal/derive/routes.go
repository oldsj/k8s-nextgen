package derive

import (
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

// The edge's rules (plans/home-trial.md, "The built-in gateway: the smallest true subset").
// Each contested choice lives in one function here, so that changing it is one edit:
//   - CertificateFor: one wildcard per declared domain, the longest that holds the host;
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

// CertificateFor finds the declared domain that holds host: the longest domain that host is
// below. covered says whether that domain's one certificate, the wildcard *.<domain>, covers
// host: only a host exactly one label below the domain. domain is "" when no declared domain
// holds host.
func CertificateFor(host string, domains []string) (domain string, covered bool) {
	for _, d := range domains {
		if (host == d || strings.HasSuffix(host, "."+d)) && len(d) > len(domain) {
			domain = d
		}
	}
	if domain == "" {
		return "", false
	}
	prefix := strings.TrimSuffix(strings.TrimSuffix(host, domain), ".")
	return domain, prefix != "" && !strings.Contains(prefix, ".")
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
	gw := "gateway: " + gateway
	if tenantDefault {
		gw += ", the tenant's default"
	}
	return []string{
		gw,
		fmt.Sprintf("served: https://%s on %s port 443 (%s); port 80 redirects to it", host, address, where),
		fmt.Sprintf("certificate: shared, *.%s of domain %s, issued by DNS challenge from %s", domain, object, directoryHost(directory)),
		fmt.Sprintf("  its limits: one key for every route under %s; the name *.%s, not %s, is public in Certificate Transparency logs; renewed when the issuer's renewal information says, else at two thirds of its life", domain, domain, host),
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
