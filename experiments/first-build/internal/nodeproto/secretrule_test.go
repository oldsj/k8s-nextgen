package nodeproto

import (
	"strings"
	"testing"
)

// The node's last-line check of what it is told to deliver. Each bad delivery is refused
// with a reason; the good set passes.
func TestCheckSecretDeliveries(t *testing.T) {
	file := func(p string) SecretDelivery {
		return SecretDelivery{Secret: "db", Version: 1, Field: "password", Deliver: "file", Path: p, Mode: 0o400, User: -1,
			Values: []SecretValue{{Field: "password"}}}
	}
	env := func(v string) SecretDelivery {
		return SecretDelivery{Secret: "db", Version: 1, Field: "password", Deliver: "environment", Variable: v,
			Values: []SecretValue{{Field: "password"}}}
	}
	with := func(d SecretDelivery, f func(*SecretDelivery)) SecretDelivery { f(&d); return d }
	good := []SecretDelivery{file("/run/secrets/db-password"), file("/run/secrets/other/pw"), env("DB_PASSWORD"), env("db_url")}
	if err := CheckSecretDeliveries(good); err != nil {
		t.Fatalf("a good set is refused: %v", err)
	}
	bad := []struct {
		name string
		ds   []SecretDelivery
		want string
	}{
		{"traversal", []SecretDelivery{file("/run/secrets/../../etc/cron.d/x")}, "plain form"},
		{"outside the place", []SecretDelivery{file("/etc/passwd")}, "not below /run/secrets/"},
		{"the place itself", []SecretDelivery{file("/run/secrets")}, "not below /run/secrets/"},
		{"relative", []SecretDelivery{file("run/secrets/x")}, "plain form"},
		{"trailing slash", []SecretDelivery{file("/run/secrets/x/")}, "plain form"},
		{"no path", []SecretDelivery{file("")}, "needs a path"},
		{"the same path twice", []SecretDelivery{file("/run/secrets/a"), file("/run/secrets/a")}, "two secrets"},
		{"nested", []SecretDelivery{file("/run/secrets/a"), file("/run/secrets/a/b")}, "inside the other"},
		{"a writable mode", []SecretDelivery{with(file("/run/secrets/a"), func(d *SecretDelivery) { d.Mode = 0o600 })}, "mode"},
		{"a setuid mode", []SecretDelivery{with(file("/run/secrets/a"), func(d *SecretDelivery) { d.Mode = 0o4400 })}, "mode"},
		{"a user that is no id", []SecretDelivery{with(file("/run/secrets/a"), func(d *SecretDelivery) { d.User = -2 })}, "user"},
		{"a field that is no file name", []SecretDelivery{with(file("/run/secrets/a"), func(d *SecretDelivery) {
			d.Field, d.Values = "", []SecretValue{{Field: "../x"}}
		})}, "file's name"},
		{"the loader's variable", []SecretDelivery{env("LD_PRELOAD")}, "LD_*"},
		{"the loader's variable in lower case", []SecretDelivery{env("ld_library_path")}, "LD_*"},
		{"the shell's variable", []SecretDelivery{env("PATH")}, "acts on"},
		{"no variable name", []SecretDelivery{env("A=B")}, "not an environment variable"},
		{"a variable twice", []SecretDelivery{env("TOKEN"), env("TOKEN")}, "also set"},
		{"an unknown way", []SecretDelivery{with(file("/run/secrets/a"), func(d *SecretDelivery) { d.Deliver = "socket" })}, "not file or environment"},
	}
	for _, c := range bad {
		err := CheckSecretDeliveries(c.ds)
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: got %v, want a refusal that says %q", c.name, err, c.want)
			continue
		}
		t.Logf("refused, %s: %v", c.name, err)
	}
}
