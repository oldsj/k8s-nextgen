package gateway

import (
	"bufio"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// Port 80's redirect stays on the routed host: a target that does not begin with "/" is 400,
// and is never appended to the host.
func TestPlainTarget(t *testing.T) {
	g := &gw{}
	g.t.Store(&table{byAddr: map[string]map[string]*route{"a": {"tasks.home.internal": {}}}})
	h := g.plain("a")
	for _, c := range []struct{ target, host, code, loc string }{
		{"x:.evil.example/", "tasks.home.internal", "400", ""},
		{"*", "tasks.home.internal", "400", ""},
		{"x:.evil.example/", "nothing.example", "400", ""},
		{"/anything?q=1", "tasks.home.internal", "308", "https://tasks.home.internal/anything?q=1"},
		{"http://tasks.home.internal/x", "tasks.home.internal", "308", "https://tasks.home.internal/x"},
		{"/x", "nothing.example", "404", ""},
		{"http://nothing.example/x", "tasks.home.internal", "404", ""},
	} {
		r, err := http.ReadRequest(bufio.NewReader(strings.NewReader("GET " + c.target + " HTTP/1.1\r\nHost: " + c.host + "\r\n\r\n")))
		if err != nil {
			t.Fatalf("%s: %v", c.target, err)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if got := w.Result().Status[:3]; got != c.code || w.Header().Get("Location") != c.loc {
			t.Errorf("GET %s at %s: %s to %q, want %s to %q", c.target, c.host, got, w.Header().Get("Location"), c.code, c.loc)
		}
	}
}
