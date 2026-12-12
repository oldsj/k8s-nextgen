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
//     cluster's own authority (CertificateFor finds a domain, or the route is refused);
//   - ClusterRouteLines: the same for a route that says certificate: cluster, under the
//     cluster's own domain.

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
// build, or "" for the two built: the domain's shared certificate, and the shared certificate
// of the cluster's own domain from the route authority (cluster).
func CertificateUnbuilt(choice string) string {
	switch choice {
	case "own":
		return "a certificate ordered for the route's own hostname"
	case "supplied":
		return "serving a certificate and key kept in a secret"
	}
	return ""
}

// The cluster's own domain (plans/first-fifteen-minutes.md, decisions 1 to 3): the one domain
// whose certificates are "cluster", issued by the route authority, whose root vouches only for
// names under it. Its name ends in ClusterDomainSuffix, the name reserved for private use, so
// that a root a person installs never vouches for a name someone holds in public DNS.
const ClusterDomainSuffix = ".internal"

// ClusterRouteLines are what plan prints under a route whose certificate is the cluster's own
// domain's: the gateway, where it is served, the certificate and its limits, that no DNS holds
// the name, the curl line with the address filled in, and the hosts line. signInHost is the
// gateway's sign-in host when the route signs people in (who members or signed-in), else "".
// A browser is sent there too, so the curl line resolves it, the hosts line names it, and one
// more line says what happens there. provider is the identity provider declared, or "" for the
// built-in sign-in, which shows a code.
func ClusterRouteLines(host, gateway string, tenantDefault bool, address, where, domain, object, signInHost, provider string) []string {
	gw := "gateway: " + gateway
	if tenantDefault {
		gw += ", the tenant's default"
	}
	resolve := address
	if strings.Contains(address, ":") {
		resolve = "[" + address + "]"
	}
	curl, names := fmt.Sprintf("curl --cacert root.pem --resolve %s:443:%s", host, resolve), host
	if signInHost != "" {
		curl += fmt.Sprintf(" --resolve %s:443:%s", signInHost, resolve)
		names += " " + signInHost
	}
	lines := []string{
		gw,
		fmt.Sprintf("served: https://%s on %s port 443 (%s); port 80 redirects to it", host, address, where),
		fmt.Sprintf("certificate: cluster, *.%s of domain %s, the cluster's own domain, issued by the cluster's route authority", domain, object),
		fmt.Sprintf("  its limits: trusted only where the cluster's root is installed, and a browser elsewhere warns; the root vouches only for names under %s; one key for every route under %s; renewed at two thirds of its 30 days", domain, domain),
		fmt.Sprintf("  no DNS holds %s: the cluster writes no record for it and answers no query for it", host),
		"  with curl, once `nextgen authority root > root.pem` has saved the root:",
		fmt.Sprintf("    %s https://%s/", curl, host),
	}
	switch {
	case signInHost != "" && provider == "":
		lines = append(lines, fmt.Sprintf("  a page load is sent to the sign-in host %s, which shows a code, and `nextgen sign-in admit CODE` admits that browser; the curl line is not a page load, and gets 401 until -H 'Accept: text/html', a cookie file (-b FILE -c FILE) and -L are added", signInHost))
	case signInHost != "":
		lines = append(lines, fmt.Sprintf("  a page load is sent to identity provider %s, and comes back through the sign-in host %s", provider, signInHost))
	}
	return append(lines,
		"  in a browser on another device, the device trusts the root, and its hosts file holds this line:",
		fmt.Sprintf("    %s %s", address, names))
}

// ClusterDomainLines are what plan prints under the cluster's own domain: where its
// certificates come from, and their limits.
func ClusterDomainLines(domain string) []string {
	return []string{
		fmt.Sprintf("certificates: cluster: controller:certificates issues one certificate for *.%s and %s from the cluster's route authority at once, with no outside call, and renews it at two thirds of its 30 days", domain, domain),
		fmt.Sprintf("  its limits: trusted only where the cluster's root is installed (`nextgen authority root` prints it), and a browser elsewhere warns; the root vouches only for names under %s, by a name constraint, so a device that trusts it trusts the cluster for no other name", domain),
		fmt.Sprintf("  no DNS holds a name under %s: the cluster writes no record and answers no query for it", domain),
		"  the route authority's key is derived from the secrets root key and never stored: the same root key gives the same root after a restart or a restore; another root key, or another domain name, gives another root, which every device must trust again",
	}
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
