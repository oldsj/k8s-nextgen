package controllers

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/mholt/acmez/v3"
	"github.com/mholt/acmez/v3/acme"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/dnswrite"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The certificates controller (plans/home-trial.md, "Build log: slice 6"). For each domain
// whose certificates half is dns-challenge, it keeps one shared certificate naming <domain>
// and *.<domain>:
//   - a self-check first: a TXT record written, seen by every authoritative server, removed;
//   - then an order by DNS challenge through acmez, with the cluster's ACME account;
//   - the account key and the certificate key are secrets in the root tenant; the certificate
//     itself, its names, issuer, expiry and next renewal are a certificate decision;
//   - renewal at the time the issuer's renewal information selects, else at two thirds of the
//     certificate's life;
//   - a failure opens R0401 (the self-check) or R0402 (the order) on the domain, with the
//     cause and the days left, and the domain is tried again after a backoff.
//
// It reads the store every pass, which is cheap for the few domains a cluster has. ACME and
// the DNS credential stay in the control plane; nothing here reaches a node.

var certificatesP = authz.Principal{Controller: admission.Certificates}

// CertOptions are the certificates controller's settings beyond the store.
type CertOptions struct {
	// Secrets reads and writes the keys and the DNS credential.
	Secrets SecretStore
	// DNSAuthority, when set, is the only authoritative server asked for every domain: a test
	// hook for a zone that is not delegated in public DNS.
	DNSAuthority string
	// Every is the pass interval; default 2 s.
	Every time.Duration
	// Backoff is the first wait after a failure, doubling to BackoffCap; defaults 1 min, 1 h.
	Backoff, BackoffCap time.Duration
}

// SecretStore is what the controller needs of internal/secrets.
type SecretStore interface {
	Read(ctx context.Context, tenant, name string) ([]byte, int64, error)
	ReadVersion(ctx context.Context, tenant, name string, n int64) ([]byte, error)
	Write(ctx context.Context, p authz.Principal, tenant, name string, value []byte) (int64, error)
	// CanWrite says why Write would refuse, writing nothing.
	CanWrite(ctx context.Context, p authz.Principal, tenant, name string) error
}

type certState struct {
	rev      string    // the domain's revision at the last attempt
	next     time.Time // no attempt before
	failures int
	// issued is a certificate the authority issued whose decision was not recorded. The next
	// attempt records it again instead of ordering another, while the domain is unchanged
	// and the certificate unexpired. It lives in memory only: a restart forgets it, and its
	// key version stays in the secret, named by nothing.
	issued *issued
	// checked is the DNS set-up (dnsSetup) whose self-check last passed. A domain whose set-up
	// differs is self-checked at once, even while its certificate needs nothing: a wrong
	// change then opens R0401 now, not at renewal. A restart forgets it; after a start, a
	// domain changed since its certificate was recorded is self-checked once.
	checked string
}

// issued is an issued certificate's decision, ready to record.
type issued struct {
	fields   map[string]json.RawMessage
	reason   string
	notAfter time.Time
	domRev   string
}

// runCertificates is the controller's loop.
func (c *Controllers) runCertificates(ctx context.Context) {
	o := c.o.Certs
	if o.Secrets == nil {
		return
	}
	if o.Every == 0 {
		o.Every = 2 * time.Second
	}
	if o.Backoff == 0 {
		o.Backoff = time.Minute
	}
	if o.BackoffCap == 0 {
		o.BackoffCap = time.Hour
	}
	st := map[ident.ID]*certState{}
	for {
		t0 := time.Now()
		if err := c.certPass(ctx, o, st); err != nil && ctx.Err() == nil {
			c.o.Logf("controller:certificates: %v", err)
		}
		if d := time.Since(t0); d > time.Second || passTimes() {
			c.o.Logf("controller:certificates: a pass took %d ms", d.Milliseconds())
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(o.Every):
		}
	}
}

type domainWork struct {
	dom  store.Object
	cert store.Object
	has  bool
	// prior is a live certificate of the same name left by a deleted domain: the first issue
	// for this domain updates it, since a name is held once.
	prior    store.Object
	hasPrior bool
	diag     store.Object
	open     bool
}

func (c *Controllers) certPass(ctx context.Context, o CertOptions, st map[ident.ID]*certState) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	k := c.k
	doms, err := store.ListAll(v, k.Root, k.Domain.Kind)
	if err != nil {
		v.Close()
		return err
	}
	var work []domainWork
	var ended []domainWork   // deleted domains whose diagnosis is still open
	var cleared []domainWork // deleted domains whose certificate still names something
	for _, d := range doms {
		if d.State != store.Live {
			delete(st, d.ID) // a deleted domain's retries end
			if dg, open, err := view.OpenDiagnosisOf(v, k, d.ID, "R0401", "R0402"); err == nil && open {
				ended = append(ended, domainWork{dom: d, diag: dg, open: true})
			}
			if recs, err := v.ByIndex(k.Certificate.Kind, kinds.StrValue(d.ID.String())); err == nil {
				for _, r := range recs {
					var names []string
					view.JSON(k.Certificate, r, "names", &names)
					if r.State == store.Live && (len(names) > 0 || view.Str(k.Certificate, r, "chain") != "") {
						cleared = append(cleared, domainWork{dom: d, cert: r, has: true})
					}
				}
			}
			continue
		}
		dkr, err := v.KindRev(d.KindRev)
		if err != nil {
			v.Close()
			return err
		}
		if view.FStr(dkr, d, kinds.DomainCertificates) != "dns-challenge" {
			continue
		}
		w := domainWork{dom: d}
		if recs, err := v.ByIndex(k.Certificate.Kind, kinds.StrValue(d.ID.String())); err == nil {
			for _, r := range recs {
				if r.State == store.Live {
					w.cert, w.has = r, true
				}
			}
		}
		if !w.has {
			if p, err := v.Object(d.Tenant, k.Certificate.Kind, d.Name); err == nil && p.State == store.Live {
				w.prior, w.hasPrior = p, true
			}
		}
		if w.diag, w.open, err = view.OpenDiagnosisOf(v, k, d.ID, "R0401", "R0402"); err != nil {
			v.Close()
			return err
		}
		work = append(work, w)
	}
	v.Close()
	for _, w := range ended {
		c.endDomainDiagnosis(ctx, w, "retired", fmt.Sprintf("domain %s: deleted; %s ends", w.dom.Name, view.Str(c.k.Diagnosis, w.diag, "code")))
	}
	for _, w := range cleared {
		c.endCertificate(ctx, w)
	}
	now := time.Now()
	for _, w := range work {
		s := st[w.dom.ID]
		if s == nil {
			s = &certState{}
			// At a start, a domain unchanged since its certificate was recorded counts as
			// self-checked: the check passed before that issue. One changed since is checked.
			if w.has && w.dom.Index.Compare(w.cert.Index) < 0 {
				s.checked = c.dnsSetup(w.dom)
			}
			st[w.dom.ID] = s
		}
		if s.rev != w.dom.Rev.String() { // the domain changed: try at once
			s.rev, s.next, s.failures = w.dom.Rev.String(), time.Time{}, 0
		}
		if c.held("certificates") {
			continue // no self-check, order or challenge from a restored control plane until lifted
		}
		if c.certCurrent(w, now) {
			s.issued = nil
			if setup := c.dnsSetup(w.dom); s.checked != setup && !now.Before(s.next) {
				if err := c.recheck(ctx, o, w); err != nil {
					s.failures++
					wait := o.Backoff
					for i := 1; i < s.failures && wait < o.BackoffCap; i++ {
						wait *= 2
					}
					s.next = now.Add(min(wait, o.BackoffCap))
					c.o.Logf("controller:certificates: domain %s: %v; next self-check in %s", w.dom.Name, err, min(wait, o.BackoffCap))
					continue
				}
				s.checked, s.failures, s.next = setup, 0, time.Time{}
			}
			continue
		}
		if now.Before(s.next) {
			continue
		}
		if err := c.certAttempt(ctx, o, w, s); err != nil {
			s.failures++
			wait := o.Backoff
			for i := 1; i < s.failures && wait < o.BackoffCap; i++ {
				wait *= 2
			}
			s.next = now.Add(min(wait, o.BackoffCap))
			c.o.Logf("controller:certificates: domain %s: %v; next attempt in %s", w.dom.Name, err, min(wait, o.BackoffCap))
			continue
		}
		s.failures, s.next = 0, time.Time{}
	}
	return nil
}

// certCurrent says whether the domain's certificate needs nothing now: it is for the domain's
// wildcard, from the domain's directory, and its renewal time has not come.
func (c *Controllers) certCurrent(w domainWork, now time.Time) bool {
	if !w.has {
		return false
	}
	k := c.k
	dkr := k.Domain
	var names []string
	view.JSON(k.Certificate, w.cert, "names", &names)
	slices.Sort(names)
	if !slices.Equal(names, derive.CertNames(view.FStr(dkr, w.dom, kinds.DomainName))) || view.Str(k.Certificate, w.cert, "directory") != view.FStr(dkr, w.dom, kinds.DomainDirectory) {
		return false
	}
	at, err := time.Parse(time.RFC3339, view.Str(k.Certificate, w.cert, "renew_at"))
	return err == nil && now.Before(at)
}

// daysLeft is the "certificate:" line of a domain diagnosis.
func (c *Controllers) daysLeft(w domainWork) string {
	if !w.has {
		return "none issued yet"
	}
	na, err := time.Parse(time.RFC3339, view.Str(c.k.Certificate, w.cert, "not_after"))
	if err != nil {
		return "none issued yet"
	}
	days := int(time.Until(na).Hours() / 24)
	if days < 0 {
		return fmt.Sprintf("the current one expired on %s", na.UTC().Format("2006-01-02"))
	}
	return fmt.Sprintf("the current one is valid for %d more days, until %s", days, na.UTC().Format("2006-01-02"))
}

// method is the DNS method and credential the domain's certificates half uses.
func (c *Controllers) method(ctx context.Context, o CertOptions, dom store.Object) (dnswrite.Method, string, error) {
	dkr := c.k.Domain
	name := view.FStr(dkr, dom, kinds.DomainCertificatesDNS)
	if name == "" {
		name = view.FStr(dkr, dom, kinds.DomainDNS)
	}
	cred := view.FStr(dkr, dom, kinds.DomainCertificatesCredential) // a secret's name in the root tenant
	if cred == "" {
		cred = view.FStr(dkr, dom, kinds.DomainCredential)
	}
	m := dnswrite.Method{Name: name, Server: view.FStr(dkr, dom, kinds.DomainServer), KeyName: view.FStr(dkr, dom, kinds.DomainKeyName),
		Zone: view.FStr(dkr, dom, kinds.DomainZone)}
	// The credential is read at the version the store recorded for this domain (its
	// secret_versions), which `secret set` and `secret roll` move: never simply the latest.
	n := view.DomainSecretVersions(dkr, dom)[cred]
	if n == 0 {
		return m, name, fmt.Errorf("its credential, secret %s: no version is recorded for the domain; set it: nextgen secret set %s --tenant root", cred, cred)
	}
	b, err := o.Secrets.ReadVersion(ctx, "root", cred, n)
	if err != nil {
		return m, name, fmt.Errorf("its credential, secret %s: %w", cred, err)
	}
	m.Secret = string(b)
	return m, name, nil
}

// certAttempt self-checks the domain's DNS and orders its certificate. A failure opens the
// diagnosis that says which step failed.
func (c *Controllers) certAttempt(ctx context.Context, o CertOptions, w domainWork, s *certState) error {
	dkr := c.k.Domain
	domain := view.FStr(dkr, w.dom, kinds.DomainName)
	if is := s.issued; is != nil {
		if is.domRev == w.dom.Rev.String() && time.Now().Before(is.notAfter) {
			if err := c.record(ctx, w, is); err != nil {
				c.openDomainDiagnosis(ctx, w, "R0402", map[string]string{"domain": domain, "directory": view.FStr(dkr, w.dom, kinds.DomainDirectory),
					"error": "recording the issued certificate: " + err.Error(), "days_left": c.daysLeft(w)})
				return fmt.Errorf("recording the issued certificate again: %w", err)
			}
			s.issued = nil
			return nil
		}
		s.issued = nil // the domain changed or the certificate expired: order again
	}
	m, mname, err := c.method(ctx, o, w.dom)
	var dw *dnswrite.Writer
	if err == nil {
		dw, err = dnswrite.New(m, domain)
	}
	if err == nil {
		dw.Authority = o.DNSAuthority
		err = selfCheck(ctx, dw, domain)
	}
	if err != nil {
		c.openDomainDiagnosis(ctx, w, "R0401", map[string]string{"domain": domain, "method": mname, "error": err.Error(), "days_left": c.daysLeft(w)})
		return fmt.Errorf("self-check: %w", err)
	}
	c.o.Logf("controller:certificates: domain %s: the DNS self-check through %s passed", w.dom.Name, mname)
	s.checked = c.dnsSetup(w.dom)
	is, err := c.order(ctx, o, w, dw)
	if err == nil {
		is.domRev = w.dom.Rev.String()
		if err = c.record(ctx, w, is); err != nil {
			s.issued = is
			err = fmt.Errorf("recording the issued certificate (kept, to record again without a new order): %w", err)
		}
	}
	if err != nil {
		c.openDomainDiagnosis(ctx, w, "R0402", map[string]string{"domain": domain, "directory": view.FStr(dkr, w.dom, kinds.DomainDirectory),
			"error": err.Error(), "days_left": c.daysLeft(w)})
		return fmt.Errorf("order: %w", err)
	}
	return nil
}

// selfCheck writes a TXT record at the domain's challenge name, waits until every
// authoritative server answers it, and removes it.
func selfCheck(ctx context.Context, dw *dnswrite.Writer, domain string) error {
	name := dnswrite.ChallengeName(domain)
	b := make([]byte, 8)
	rand.Read(b)
	value := "nextgen-self-check-" + hex.EncodeToString(b)
	cctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if err := dw.Present(cctx, name, value); err != nil {
		return err
	}
	_, werr := dw.Wait(cctx, name, value, true)
	cerr := dw.Clear(cctx, name, value)
	if werr != nil {
		return werr
	}
	return cerr
}

// solver answers DNS-01 challenges through the domain's writer.
type solver struct{ dw *dnswrite.Writer }

func (s solver) Present(ctx context.Context, ch acme.Challenge) error {
	return s.dw.Present(ctx, ch.DNS01TXTRecordName(), ch.DNS01KeyAuthorization())
}

func (s solver) Wait(ctx context.Context, ch acme.Challenge) error {
	wctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	_, err := s.dw.Wait(wctx, ch.DNS01TXTRecordName(), ch.DNS01KeyAuthorization(), true)
	return err
}

func (s solver) CleanUp(ctx context.Context, ch acme.Challenge) error {
	return s.dw.Clear(ctx, ch.DNS01TXTRecordName(), ch.DNS01KeyAuthorization())
}

// order places the order for <domain> and *.<domain>, keeps the key, and returns the decision
// to record.
func (c *Controllers) order(ctx context.Context, o CertOptions, w domainWork, dw *dnswrite.Writer) (*issued, error) {
	k, dkr := c.k, c.k.Domain
	domain := view.FStr(dkr, w.dom, kinds.DomainName)
	directory := view.FStr(dkr, w.dom, kinds.DomainDirectory)
	hc, err := httpClient(view.FStr(dkr, w.dom, kinds.DomainDirectoryRoot))
	if err != nil {
		return nil, err
	}
	cl := acmez.Client{Client: &acme.Client{Directory: directory, HTTPClient: hc, UserAgent: "nextgen"},
		ChallengeSolvers: map[string]acmez.Solver{acme.ChallengeTypeDNS01: solver{dw}}}
	octx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	// The certificate's key is kept under a reserved name. If someone else's secret holds that
	// name, the key could not be kept, so nothing is ordered: each order would issue a
	// certificate that is thrown away and count against the authority's limits.
	if err := o.Secrets.CanWrite(octx, certificatesP, "root", derive.CertificateKeySecret(w.dom.Name)); err != nil {
		return nil, fmt.Errorf("nothing is ordered, since the certificate's key could not be kept: %w; destroy each version that has a value, nextgen secret destroy %s --version N --tenant root, and controller:certificates makes its own",
			err, derive.CertificateKeySecret(w.dom.Name))
	}
	accountKey, err := c.key(octx, o, derive.AccountKeySecret, false)
	if err != nil {
		return nil, fmt.Errorf("the account key: %w", err)
	}
	acct := acme.Account{TermsOfServiceAgreed: true, PrivateKey: accountKey}
	if ct := view.FStr(dkr, w.dom, kinds.DomainContact); ct != "" {
		acct.Contact = []string{"mailto:" + ct}
	}
	if acct, err = cl.NewAccount(octx, acct); err != nil {
		return nil, fmt.Errorf("the ACME account: %w", err)
	}
	certKey, err := c.key(octx, o, derive.CertificateKeySecret(w.dom.Name), true)
	if err != nil {
		return nil, fmt.Errorf("the certificate key: %w", err)
	}
	names := derive.CertNames(domain)
	csr, err := acmez.NewCSR(certKey, names)
	if err != nil {
		return nil, err
	}
	params, err := acmez.OrderParametersFromCSR(acct, csr)
	if err != nil {
		return nil, err
	}
	var prev *x509.Certificate
	if w.has {
		prev, _ = leafOf(view.Str(k.Certificate, w.cert, "chain"))
		params.Replaces = prev
	}
	certs, err := cl.ObtainCertificate(octx, params)
	if err != nil && prev != nil {
		// An issuer that refuses the replacement hint still issues without it.
		params.Replaces = nil
		certs, err = cl.ObtainCertificate(octx, params)
	}
	if err != nil {
		return nil, err
	}
	if len(certs) == 0 {
		return nil, errors.New("the issuer returned no certificate")
	}
	chain := string(certs[0].ChainPEM)
	leaf, err := leafOf(chain)
	if err != nil {
		return nil, err
	}
	// The key is kept only once a certificate for it exists; a failed order leaves the last
	// version as it was.
	keyVersion, err := o.Secrets.Write(octx, certificatesP, "root", derive.CertificateKeySecret(w.dom.Name), marshalKey(certKey))
	if err != nil {
		return nil, fmt.Errorf("keeping the certificate key: %w", err)
	}
	renewAt, renewBy, floored := renewal(octx, cl.Client, leaf, time.Now())
	got := slices.Clone(leaf.DNSNames)
	slices.Sort(got)
	fields := map[string]json.RawMessage{
		"domain": raw(w.dom.ID.String()), "names": raw(got), "issuer": raw(leaf.Issuer.String()),
		"serial": raw(leaf.SerialNumber.Text(16)), "not_before": raw(leaf.NotBefore.UTC().Format(time.RFC3339)),
		"not_after": raw(leaf.NotAfter.UTC().Format(time.RFC3339)), "renew_at": raw(renewAt.UTC().Format(time.RFC3339)),
		"renew_by": raw(renewBy), "chain": raw(chain), "key_secret": raw(derive.CertificateKeySecret(w.dom.Name)),
		"key_version": raw(keyVersion), "directory": raw(directory), "account": raw(acct.Location)}
	return &issued{fields: fields, notAfter: leaf.NotAfter,
		reason: fmt.Sprintf("certificate %s issued by %s, expires %s, renew at %s (%s%s)", strings.Join(got, ","),
			leaf.Issuer.CommonName, leaf.NotAfter.UTC().Format(time.RFC3339), renewAt.UTC().Format(time.RFC3339), renewBy, floored)}, nil
}

// record writes an issued certificate's decision: an insert for the domain's first, else an
// update of its certificate, which leaves domain alone (it is set when the certificate is
// made). It ends an open diagnosis on the domain.
func (c *Controllers) record(ctx context.Context, w domainWork, is *issued) error {
	row := admission.DecisionRow{Op: "insert", Kind: "certificate", Name: w.dom.Name, Fields: is.fields}
	if !w.has && w.hasPrior {
		row = admission.DecisionRow{Op: "update", Kind: "certificate", ID: w.prior.ID, Prev: w.prior.Rev, Fields: is.fields}
	}
	if w.has {
		fields := maps.Clone(is.fields)
		delete(fields, "domain")
		row = admission.DecisionRow{Op: "update", Kind: "certificate", ID: w.cert.ID, Prev: w.cert.Rev, Fields: fields}
	}
	d := admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID, Reason: is.reason,
		Rows: []admission.DecisionRow{row}}
	if w.open {
		d.Rows = append(d.Rows, admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: w.diag.ID, Prev: w.diag.Rev,
			Fields: map[string]json.RawMessage{"state": raw("ended"), "end_reason": raw("ready")}})
	}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	return c.decide(ctx, v, certificatesP, d)
}

// renewal is when to renew: the time the issuer's renewal information selects, else two
// thirds of the way through the certificate's life. Neither is earlier than a third of the
// life after now (or after not-before, when that is later): a renewal time already past, or
// one moments away, would order again at once after every issue, a loop that a strange
// answer from an authority could start. The third string says when the floor was used.
func renewal(ctx context.Context, cl *acme.Client, leaf *x509.Certificate, now time.Time) (time.Time, string, string) {
	life := leaf.NotAfter.Sub(leaf.NotBefore)
	at, by := leaf.NotBefore.Add(life*2/3), "two-thirds"
	if ri, err := cl.GetRenewalInfo(ctx, leaf); err == nil && ri.HasWindow() && !ri.SelectedTime.IsZero() {
		at, by = ri.SelectedTime, "ari"
	}
	if floor := renewalFloor(leaf.NotBefore, leaf.NotAfter, now); at.Before(floor) {
		return floor, by, fmt.Sprintf("; its time %s was earlier than a third of the life from now, so that is used", at.UTC().Format(time.RFC3339))
	}
	return at, by, ""
}

// renewalFloor is the earliest renewal time renewal gives: a third of the certificate's life
// after now, or after not-before when that is later.
func renewalFloor(notBefore, notAfter, now time.Time) time.Time {
	from := now
	if notBefore.After(now) {
		from = notBefore
	}
	return from.Add(notAfter.Sub(notBefore) / 3)
}

// key reads the ECDSA P-256 key kept in secret name, or makes one. A key made for a
// certificate (fresh) is new for every order and kept by the caller once the order succeeds;
// the account key is kept at once and reused.
func (c *Controllers) key(ctx context.Context, o CertOptions, name string, fresh bool) (crypto.Signer, error) {
	if !fresh {
		b, _, err := o.Secrets.Read(ctx, "root", name)
		if err == nil {
			return parseKey(b)
		}
		if !errors.Is(err, store.ErrNotFound) {
			return nil, err
		}
	}
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	if !fresh {
		if _, err := o.Secrets.Write(ctx, certificatesP, "root", name, marshalKey(k)); err != nil {
			return nil, err
		}
	}
	return k, nil
}

func marshalKey(k crypto.Signer) []byte {
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func parseKey(b []byte) (crypto.Signer, error) {
	blk, _ := pem.Decode(b)
	if blk == nil {
		return nil, errors.New("the key is not PEM")
	}
	k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
	if err != nil {
		return nil, err
	}
	s, ok := k.(crypto.Signer)
	if !ok {
		return nil, errors.New("the key cannot sign")
	}
	return s, nil
}

func leafOf(chain string) (*x509.Certificate, error) {
	blk, _ := pem.Decode([]byte(chain))
	if blk == nil {
		return nil, errors.New("the chain is not PEM")
	}
	return x509.ParseCertificate(blk.Bytes)
}

// httpClient trusts the system's roots and, when set, one more: the test authority's.
func httpClient(extraRoot string) (*http.Client, error) {
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if extraRoot != "" && !pool.AppendCertsFromPEM([]byte(extraRoot)) {
		return nil, errors.New("directory_root holds no PEM certificate")
	}
	return &http.Client{Timeout: 30 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}}}, nil
}

// endDomainDiagnosis ends a deleted domain's open diagnosis, as retired.
func (c *Controllers) endDomainDiagnosis(ctx context.Context, w domainWork, endReason, reason string) {
	d := admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID, Reason: reason,
		Rows: []admission.DecisionRow{{Op: "update", Kind: "diagnosis", ID: w.diag.ID, Prev: w.diag.Rev, Fields: map[string]json.RawMessage{
			"state": raw("ended"), "end_reason": raw(endReason)}}}}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return
	}
	if err := c.decide(ctx, v, certificatesP, d); err != nil {
		c.o.Logf("controller:certificates: domain %s: %v", w.dom.Name, err)
	}
}

// openDomainDiagnosis opens code on the domain, replacing an open one with another code. The
// same code open already writes nothing: the facts of the first failure stand, and the log
// has each attempt.
func (c *Controllers) openDomainDiagnosis(ctx context.Context, w domainWork, code string, facts map[string]string) {
	if w.open && view.Str(c.k.Diagnosis, w.diag, "code") == code {
		return
	}
	newID := ident.New()
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: newID, Name: w.dom.Name, Fields: map[string]json.RawMessage{
		"target": raw(w.dom.ID.String()), "target_rev": raw(w.dom.Rev.String()), "code": raw(code), "state": raw("open"), "facts": raw(facts)}}
	line := code
	if decl, ok := c.k.Domain.Diagnosis(code); ok {
		line = diag.Render(decl, facts).Line()
	}
	d := admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID, Reason: "opens " + line,
		Rows: []admission.DecisionRow{ins}}
	if w.open {
		d.Rows = []admission.DecisionRow{{Op: "update", Kind: "diagnosis", ID: w.diag.ID, Prev: w.diag.Rev, Fields: map[string]json.RawMessage{
			"state": raw("ended"), "end_reason": raw("replaced"), "replaced_by": raw(newID.String())}}, ins}
	}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return
	}
	if err := c.decide(ctx, v, certificatesP, d); err != nil {
		c.o.Logf("controller:certificates: domain %s: %v", w.dom.Name, err)
	}
}

// endCertificate ends a deleted domain's certificate decision: the record stays, with its
// serial, issuer, dates and the key secret it used, but it names no host and holds no chain,
// so nothing can serve it. A domain declared again under the same name takes the record over
// at its first issue. The key's secret is left for `secret destroy`, as the delete's plan says.
func (c *Controllers) endCertificate(ctx context.Context, w domainWork) {
	d := admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
		Reason: fmt.Sprintf("domain %s: deleted; its certificate (serial %s) ends: it names no host and its chain is dropped",
			w.dom.Name, view.Str(c.k.Certificate, w.cert, "serial")),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "certificate", ID: w.cert.ID, Prev: w.cert.Rev, Fields: map[string]json.RawMessage{
			"names": raw([]string{}), "chain": raw(""), "renew_at": raw("")}}}}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return
	}
	if err := c.decide(ctx, v, certificatesP, d); err != nil {
		c.o.Logf("controller:certificates: domain %s: ending its certificate: %v", w.dom.Name, err)
	}
}

// dnsSetup is what the domain's DNS self-check depends on: the certificates half's method,
// server, key name, zone and credential with its recorded version.
func (c *Controllers) dnsSetup(dom store.Object) string {
	dkr := c.k.Domain
	name := view.FStr(dkr, dom, kinds.DomainCertificatesDNS)
	if name == "" {
		name = view.FStr(dkr, dom, kinds.DomainDNS)
	}
	cred := view.FStr(dkr, dom, kinds.DomainCertificatesCredential)
	if cred == "" {
		cred = view.FStr(dkr, dom, kinds.DomainCredential)
	}
	return strings.Join([]string{name, view.FStr(dkr, dom, kinds.DomainServer), view.FStr(dkr, dom, kinds.DomainKeyName),
		view.FStr(dkr, dom, kinds.DomainZone), cred, strconv.FormatInt(view.DomainSecretVersions(dkr, dom)[cred], 10)}, "\x00")
}

// recheck self-checks a domain whose certificate needs nothing but whose DNS set-up changed.
// A failure opens R0401 at once; a pass ends an open R0401.
func (c *Controllers) recheck(ctx context.Context, o CertOptions, w domainWork) error {
	domain := view.FStr(c.k.Domain, w.dom, kinds.DomainName)
	m, mname, err := c.method(ctx, o, w.dom)
	var dw *dnswrite.Writer
	if err == nil {
		dw, err = dnswrite.New(m, domain)
	}
	if err == nil {
		dw.Authority = o.DNSAuthority
		err = selfCheck(ctx, dw, domain)
	}
	if err != nil {
		c.openDomainDiagnosis(ctx, w, "R0401", map[string]string{"domain": domain, "method": mname, "error": err.Error(), "days_left": c.daysLeft(w)})
		return fmt.Errorf("self-check after a change to its DNS set-up: %w", err)
	}
	c.o.Logf("controller:certificates: domain %s: the DNS self-check through %s passed", w.dom.Name, mname)
	if w.open && view.Str(c.k.Diagnosis, w.diag, "code") == "R0401" {
		c.endDomainDiagnosis(ctx, w, "ready", fmt.Sprintf("domain %s: the DNS self-check through %s passed; R0401 ends", w.dom.Name, mname))
	}
	return nil
}

// passTimes is a test hook: with it, the certificates and records controllers log every
// pass's time, for scripts/cp-scale.sh. Without it they log a pass over 1 s, and the records
// controller a pass that sent DNS queries.
func passTimes() bool {
	return os.Getenv("NEXTGEN_TEST_HOOKS") == "1" && os.Getenv("NEXTGEN_TEST_PASS_TIMES") == "1"
}
