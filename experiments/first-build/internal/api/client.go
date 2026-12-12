package api

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authority/trust"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Client calls the API with one bearer token.
type Client struct {
	Base  string // "http://127.0.0.1:PORT"
	Token string
	HTTP  *http.Client
}

// ErrConnection means the server could not be reached, or the connection was lost before a reply.
var ErrConnection = errors.New("connection lost")

// StatusError is a refusal from the server.
type StatusError struct {
	Code       int
	Msg        string
	Rejections []kinds.Rejection
}

func (e *StatusError) Error() string { return e.Msg }

// Dial returns a client for the server whose address is in dir/nextgen.addr, or at server
// (plans/node-link.md, N4). https:// needs pins, the cluster's authority pins
// (trust.ParsePins): the control plane's certificate must chain to one of them
// (trust.ClientConfig), never to the system's roots, and only HTTP/1.1 is spoken. Plain
// http:// is dialled only to a literal loopback IP, since a person's token would otherwise
// cross a network in the clear. Anything else is refused before any connection, and a
// redirect is held to the same rules.
func Dial(dir, server, token string, pins []string) (*Client, error) {
	if server == "" {
		if dir == "" {
			return nil, errors.New("--dir or --server is required")
		}
		b, err := os.ReadFile(filepath.Join(dir, "nextgen.addr"))
		if err != nil {
			return nil, fmt.Errorf("%w: no server address: %v", ErrConnection, err)
		}
		server = "http://" + strings.TrimSpace(string(b))
	}
	if err := checkServer(server, pins); err != nil {
		return nil, err
	}
	// The client's own transport, never http.DefaultTransport: no proxy from the environment,
	// and HTTP/1.1 only.
	tr := &http.Transport{DialContext: (&net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
		IdleConnTimeout: 90 * time.Second, TLSHandshakeTimeout: 10 * time.Second}
	tr.Protocols = new(http.Protocols)
	tr.Protocols.SetHTTP1(true)
	if len(pins) > 0 {
		cfg := trust.ClientConfig(pins)
		verify := cfg.VerifyConnection
		cfg.VerifyConnection = func(cs tls.ConnectionState) error {
			if err := verify(cs); err != nil {
				return fmt.Errorf("%w: %w", ErrUntrusted, err)
			}
			return nil
		}
		tr.TLSClientConfig = cfg
	}
	hc := &http.Client{Transport: tr, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if err := checkServer(req.URL.String(), pins); err != nil {
			return err
		}
		if len(via) >= 10 {
			return errors.New("stopped after 10 redirects")
		}
		return nil
	}}
	return &Client{Base: strings.TrimRight(server, "/"), Token: token, HTTP: hc}, nil
}

// Conns lets the client keep up to n idle connections to the server, for a load of n
// concurrent requests. The redirect rule and the transport's settings are kept: replacing
// HTTP with a bare http.Client would drop them (the verification's L3).
func (c *Client) Conns(n int) {
	if tr, ok := c.HTTP.Transport.(*http.Transport); ok {
		tr.MaxIdleConnsPerHost = n
	}
}

// ErrUntrusted is wrapped by a call's error when the control plane's certificate is refused:
// it does not chain to a pinned authority, or breaks another of trust.Verify's rules. No
// request was written, so the token was not sent.
var ErrUntrusted = errors.New("the control plane is not trusted")

// checkServer refuses a URL the client will not dial: https:// without a pin, plain http://
// to anything but a literal loopback IP, and any other scheme.
func checkServer(server string, pins []string) error {
	u, err := url.Parse(server)
	if err != nil {
		return err
	}
	switch u.Scheme {
	case "https":
		if len(pins) == 0 {
			return fmt.Errorf("%s: https:// needs the cluster's authority pin, --authority sha256:HEX (or $NEXTGEN_AUTHORITY), as `nextgen authority --dir DIR` prints it on the control plane's machine", server)
		}
		if u.Hostname() == "" {
			return fmt.Errorf("%s: no host", server)
		}
		return nil
	case "http":
		if !nodeproto.LoopbackIP(u.Hostname()) {
			return fmt.Errorf("%s: plain http:// is dialled only to a loopback IP (127.0.0.1 or [::1], written as an IP): beyond this machine the token would cross in the clear; use https:// with --authority", server)
		}
		return nil
	}
	return fmt.Errorf("%s: the API is dialled with https:// and --authority, or with http:// to a loopback IP", server)
}

func (c *Client) do(ctx context.Context, method, path string, q url.Values, body io.Reader) (*http.Response, error) {
	u := c.Base + path
	if len(q) > 0 {
		u += "?" + q.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, method, u, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		if errors.Is(err, ErrUntrusted) {
			return nil, err // not a lost connection: this control plane is refused
		}
		return nil, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	if resp.StatusCode/100 != 2 {
		defer resp.Body.Close()
		var e Error
		b, _ := io.ReadAll(resp.Body)
		if json.Unmarshal(b, &e) != nil || e.Error == "" {
			e.Error = strings.TrimSpace(string(b))
		}
		return nil, &StatusError{Code: resp.StatusCode, Msg: e.Error, Rejections: e.Rejections}
	}
	return resp, nil
}

func (c *Client) get(ctx context.Context, path string, q url.Values, out any) error {
	resp, err := c.do(ctx, http.MethodGet, path, q, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	dec := json.NewDecoder(resp.Body)
	dec.UseNumber()
	if err := dec.Decode(out); err != nil {
		return fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return nil
}

func (c *Client) Object(ctx context.Context, tenant, kind, name string) (Object, error) {
	var o Object
	err := c.get(ctx, "/v1/object", url.Values{"tenant": {tenant}, "kind": {kind}, "name": {name}}, &o)
	return o, err
}

func (c *Client) ObjectByID(ctx context.Context, id, at string) (Object, error) {
	q := url.Values{"id": {id}}
	if at != "" {
		q.Set("at", at)
	}
	var o Object
	err := c.get(ctx, "/v1/object", q, &o)
	return o, err
}

func (c *Client) Objects(ctx context.Context, tenant, kind string) ([]Object, error) {
	return c.ObjectsAt(ctx, tenant, kind, "")
}

// ObjectAt is Object as of an index or a commit time; at "" is now.
func (c *Client) ObjectAt(ctx context.Context, tenant, kind, name, at string) (Object, error) {
	q := url.Values{"tenant": {tenant}, "kind": {kind}, "name": {name}}
	if at != "" {
		q.Set("at", at)
	}
	var o Object
	err := c.get(ctx, "/v1/object", q, &o)
	return o, err
}

// ObjectsAt is Objects as of an index or a commit time; at "" is now.
func (c *Client) ObjectsAt(ctx context.Context, tenant, kind, at string) ([]Object, error) {
	q := url.Values{"tenant": {tenant}, "kind": {kind}}
	if at != "" {
		q.Set("at", at)
	}
	var o []Object
	err := c.get(ctx, "/v1/objects", q, &o)
	return o, err
}

func (c *Client) History(ctx context.Context, id string) ([]Object, error) {
	var o []Object
	err := c.get(ctx, "/v1/history", url.Values{"id": {id}}, &o)
	return o, err
}

// Changesets returns all of a tenant's changesets, a page per request. The pages are separate
// reads, so a changeset committed meanwhile may or may not appear.
func (c *Client) Changesets(ctx context.Context, tenant string) ([]Changeset, error) {
	var all []Changeset
	after := ""
	for {
		var o []Changeset
		q := url.Values{"tenant": {tenant}}
		if after != "" {
			q.Set("after", after)
		}
		if err := c.get(ctx, "/v1/changesets", q, &o); err != nil {
			return all, err
		}
		all = append(all, o...)
		if len(o) == 0 || len(o) < changesetPage {
			return all, nil
		}
		after = o[len(o)-1].ID.String()
	}
}

// DecisionQuery filters Decisions. After is a log index as status prints it ("57") or with
// its generation ("1.57").
type DecisionQuery struct {
	After, Tenant, Workload, Target, Kind, Controller string
}

// Decisions lists every decision the query matches, in log order, a page at a time.
func (c *Client) Decisions(ctx context.Context, dq DecisionQuery) ([]Decision, error) {
	var all []Decision
	after := dq.After
	for {
		q := url.Values{}
		for k, v := range map[string]string{"after": after, "tenant": dq.Tenant, "workload": dq.Workload,
			"target": dq.Target, "kind": dq.Kind, "controller": dq.Controller} {
			if v != "" {
				q.Set(k, v)
			}
		}
		var o []Decision
		if err := c.get(ctx, "/v1/decisions", q, &o); err != nil {
			return all, err
		}
		all = append(all, o...)
		if len(o) < decisionPage {
			return all, nil
		}
		after = o[len(o)-1].Index.String()
	}
}

func (c *Client) Status(ctx context.Context) ([]Figure, error) {
	var o []Figure
	err := c.get(ctx, "/v1/status", nil, &o)
	return o, err
}

func (c *Client) Snapshot(ctx context.Context) (SnapshotReply, error) {
	resp, err := c.do(ctx, http.MethodPost, "/v1/snapshot", nil, strings.NewReader("{}"))
	if err != nil {
		return SnapshotReply{}, err
	}
	defer resp.Body.Close()
	var r SnapshotReply
	if err := json.NewDecoder(resp.Body).Decode(&r); err != nil {
		return r, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return r, nil
}

// Subscribe calls f for each change until f returns false, ctx ends or the stream closes.
func (c *Client) Subscribe(ctx context.Context, from, kind, tenant string, f func(Change) bool) error {
	q := url.Values{}
	for k, v := range map[string]string{"from": from, "kind": kind, "tenant": tenant} {
		if v != "" {
			q.Set(k, v)
		}
	}
	resp, err := c.do(ctx, http.MethodGet, "/v1/subscribe", q, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 1<<20), 16<<20)
	for sc.Scan() {
		var ch Change
		if err := json.Unmarshal(sc.Bytes(), &ch); err != nil {
			return err
		}
		if !f(ch) {
			return nil
		}
	}
	if err := sc.Err(); err != nil && ctx.Err() == nil {
		return fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return nil
}

func (c *Client) post(ctx context.Context, path string, in, out any) error {
	b, err := json.Marshal(in)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, path, nil, bytes.NewReader(b))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		return fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return nil
}

func (c *Client) Plan(ctx context.Context, r admission.PlanRequest) (admission.Plan, error) {
	var p admission.Plan
	err := c.post(ctx, "/v1/plan", r, &p)
	return p, err
}

func (c *Client) Apply(ctx context.Context, r admission.ApplyRequest) (admission.Result, error) {
	var res admission.Result
	err := c.post(ctx, "/v1/apply", r, &res)
	return res, err
}

func (c *Client) Approve(ctx context.Context, r admission.ApproveRequest) (admission.Result, error) {
	var res admission.Result
	err := c.post(ctx, "/v1/approve", r, &res)
	return res, err
}

func (c *Client) CheckOutcomes(ctx context.Context) (CheckReply, error) {
	var r CheckReply
	err := c.get(ctx, "/v1/check/outcomes", nil, &r)
	return r, err
}

func (c *Client) TestCrash(ctx context.Context, point string, n int) error {
	var r CrashRequest
	return c.post(ctx, "/v1/test/crash", CrashRequest{point, n}, &r)
}

// Node gives a node's session info.
func (c *Client) Node(ctx context.Context, name string) (session.Info, error) {
	var o session.Info
	err := c.get(ctx, "/v1/node", url.Values{"name": {name}}, &o)
	return o, err
}

// NodeRemove removes a node (decision 5 of plans/stage4.md). It answers the node's name and
// the enrolment lines.
// RestoreLive says this restored control plane is the live one.
func (c *Client) RestoreLive(ctx context.Context) (RestoreLive, error) {
	var o RestoreLive
	resp, err := c.do(ctx, http.MethodPost, "/v1/restore/live", nil, nil)
	if err != nil {
		return o, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&o); err != nil {
		return o, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return o, nil
}

func (c *Client) NodeRemove(ctx context.Context, name string) (NodeRemoved, error) {
	var o NodeRemoved
	resp, err := c.do(ctx, http.MethodPost, "/v1/node/remove", url.Values{"name": {name}}, nil)
	if err != nil {
		return o, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&o); err != nil {
		return o, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return o, nil
}

// Secret sends one secret command that writes; with planOnly it only plans. Values go in the
// body and nowhere else.
func (c *Client) Secret(ctx context.Context, tenant, name string, op SecretOp, planOnly bool) (secrets.Reply, error) {
	var o secrets.Reply
	path := "/v1/secret/apply"
	if planOnly {
		path = "/v1/secret/plan"
	}
	b, err := json.Marshal(op)
	if err != nil {
		return o, err
	}
	defer clear(b)
	resp, err := c.do(ctx, http.MethodPost, path, url.Values{"tenant": {tenant}, "name": {name}}, bytes.NewReader(b))
	if err != nil {
		return o, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&o); err != nil {
		return o, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return o, nil
}

// SecretAdopt sends `secret adopt`; with planOnly it only plans. Neither the request nor the
// reply holds a value.
func (c *Client) SecretAdopt(ctx context.Context, tenant string, req secrets.AdoptRequest, planOnly bool) (secrets.AdoptReply, error) {
	var o secrets.AdoptReply
	path := "/v1/secret/adopt/apply"
	if planOnly {
		path = "/v1/secret/adopt/plan"
	}
	b, err := json.Marshal(req)
	if err != nil {
		return o, err
	}
	resp, err := c.do(ctx, http.MethodPost, path, url.Values{"tenant": {tenant}}, bytes.NewReader(b))
	if err != nil {
		return o, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&o); err != nil {
		return o, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return o, nil
}

// SecretReveal asks for one field's value. The server refuses an agent's token.
func (c *Client) SecretReveal(ctx context.Context, tenant, name, field string, version int64) (secrets.Revealed, error) {
	var o secrets.Revealed
	q := url.Values{"tenant": {tenant}, "name": {name}}
	if field != "" {
		q.Set("field", field)
	}
	if version > 0 {
		q.Set("version", fmt.Sprint(version))
	}
	resp, err := c.do(ctx, http.MethodPost, "/v1/secret/reveal", q, nil)
	if err != nil {
		return o, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&o); err != nil {
		return o, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return o, nil
}

// SecretShow describes one secret; SecretList every secret of a tenant. Neither holds a value.
func (c *Client) SecretShow(ctx context.Context, tenant, name string) (secrets.Info, error) {
	var o secrets.Info
	err := c.get(ctx, "/v1/secret/show", url.Values{"tenant": {tenant}, "name": {name}}, &o)
	return o, err
}

func (c *Client) SecretList(ctx context.Context, tenant string) ([]secrets.Info, error) {
	var o []secrets.Info
	err := c.get(ctx, "/v1/secret/list", url.Values{"tenant": {tenant}}, &o)
	return o, err
}

// NodeRemoved is node remove's answer.
type NodeRemoved struct {
	Removed  string   `json:"removed"`
	Enrolled []string `json:"enrolled"`
}

// View gives a workload's view.
func (c *Client) View(ctx context.Context, tenant, kind, name string) (view.Workload, error) {
	var o view.Workload
	err := c.get(ctx, "/v1/view", url.Values{"tenant": {tenant}, "kind": {kind}, "name": {name}}, &o)
	return o, err
}

// Explain asks what happened. q holds one of changeset, request (with actor), id, or tenant,
// kind and name.
func (c *Client) Explain(ctx context.Context, q url.Values) (view.Explanation, error) {
	var o view.Explanation
	err := c.get(ctx, "/v1/explain", q, &o)
	return o, err
}
