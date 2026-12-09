package derive

import (
	"fmt"
	"regexp"
	"strings"
)

// The edge's rules (plans/home-trial.md, "The built-in gateway: the smallest true subset").
// Each contested choice lives in one function here, so that changing it is one edit:
//   - CertificateFor: one wildcard per provider domain;
//   - Unserved: which who and where values this release serves;
//   - RouteLines: what plan says a route gets, including that no route falls back to the
//     cluster's own authority (CertificateFor finds a provider, or the route is refused).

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

// CertificateFor finds the provider domain that holds host: the longest domain that host is
// below. covered says whether that domain's one certificate, the wildcard *.<domain>, covers
// host: only a host exactly one label below the domain. domain is "" when no provider's domain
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
// its certificate.
func RouteLines(host, gateway string, tenantDefault bool, address, where, domain, provider string) []string {
	gw := "gateway: " + gateway
	if tenantDefault {
		gw += ", the tenant's default"
	}
	return []string{
		gw,
		fmt.Sprintf("served: https://%s on %s port 443 (%s); port 80 redirects to it", host, address, where),
		fmt.Sprintf("certificate: *.%s, from certificate_provider %s", domain, provider),
	}
}
