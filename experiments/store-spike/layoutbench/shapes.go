package main

import (
	"database/sql"
	"fmt"
	"os"
	"strings"
	"time"
)

// shapes: a worked example of a union, a list and a map in one kind,
// presented as the same logical tables in both layouts.
//
// Logical kind `service` (kind rev 1):
//   name      text
//   endpoint  union { http {port, path} | tcp {port} | unix {socket} }
//   ports     list of {name, port}
//   labels    map text -> text
//
// Logical tables a tenant sees (proposal):
//   service(id, rev, tenant, name, endpoint_case, endpoint_http_port,
//           endpoint_http_path, endpoint_tcp_port, endpoint_unix_socket)
//   service_ports(service_id, ord, name, port)       -- list -> child table with ordinal
//   service_labels(service_id, key, value)           -- map  -> child table keyed by map key
//   hv_service, hv_service_ports, hv_service_labels  -- history, each row carrying the parent's rev

type svc struct {
	id, name string
	epCase   string
	epA      any // port or socket
	epPath   any
	ports    [][2]any
	labels   [][2]string
}

func svcJSON(s svc) string {
	var ep string
	switch s.epCase {
	case "http":
		ep = fmt.Sprintf(`{"http":{"port":%v,"path":%q}}`, s.epA, s.epPath)
	case "tcp":
		ep = fmt.Sprintf(`{"tcp":{"port":%v}}`, s.epA)
	case "unix":
		ep = fmt.Sprintf(`{"unix":{"socket":%q}}`, s.epA)
	}
	var ps, ls []string
	for _, p := range s.ports {
		ps = append(ps, fmt.Sprintf(`{"name":%q,"port":%v}`, p[0], p[1]))
	}
	for _, l := range s.labels {
		ls = append(ls, fmt.Sprintf(`%q:%q`, l[0], l[1]))
	}
	return fmt.Sprintf(`{"name":%q,"endpoint":%s,"ports":[%s],"labels":{%s}}`, s.name, ep, strings.Join(ps, ","), strings.Join(ls, ","))
}

var shapeDDL = map[string][]string{
	"A": {
		`CREATE TABLE k_service_r1(id TEXT PRIMARY KEY, rev INTEGER, tenant TEXT, name TEXT,
  endpoint_case TEXT NOT NULL CHECK (endpoint_case IN ('http','tcp','unix')),
  endpoint_http_port INTEGER, endpoint_http_path TEXT, endpoint_tcp_port INTEGER, endpoint_unix_socket TEXT,
  CHECK ((endpoint_case='http') = (endpoint_http_port IS NOT NULL)),
  CHECK ((endpoint_case='tcp')  = (endpoint_tcp_port IS NOT NULL)),
  CHECK ((endpoint_case='unix') = (endpoint_unix_socket IS NOT NULL)))`,
		`CREATE TABLE k_service_r1_ports(service_id TEXT REFERENCES k_service_r1(id), ord INTEGER, name TEXT, port INTEGER, PRIMARY KEY(service_id, ord))`,
		`CREATE TABLE k_service_r1_labels(service_id TEXT REFERENCES k_service_r1(id), key TEXT, value TEXT, PRIMARY KEY(service_id, key))`,
		`CREATE INDEX k_service_r1_labels_kv ON k_service_r1_labels(key, value)`,
		`CREATE TABLE h_service_r1(id TEXT, rev INTEGER, tenant TEXT, op TEXT, name TEXT, endpoint_case TEXT, endpoint_http_port INTEGER, endpoint_http_path TEXT, endpoint_tcp_port INTEGER, endpoint_unix_socket TEXT, PRIMARY KEY(id, rev))`,
		`CREATE TABLE h_service_r1_ports(service_id TEXT, rev INTEGER, ord INTEGER, name TEXT, port INTEGER, PRIMARY KEY(service_id, rev, ord))`,
		`CREATE TABLE h_service_r1_labels(service_id TEXT, rev INTEGER, key TEXT, value TEXT, PRIMARY KEY(service_id, rev, key))`,
		`CREATE VIEW service AS SELECT * FROM k_service_r1`,
		`CREATE VIEW service_ports AS SELECT * FROM k_service_r1_ports`,
		`CREATE VIEW service_labels AS SELECT * FROM k_service_r1_labels`,
		`CREATE VIEW hv_service AS SELECT * FROM h_service_r1`,
		`CREATE VIEW hv_service_ports AS SELECT * FROM h_service_r1_ports`,
		`CREATE VIEW hv_service_labels AS SELECT * FROM h_service_r1_labels`,
	},
	"B": {
		`CREATE TABLE obj(kind TEXT, kind_rev INTEGER, id TEXT, rev INTEGER, tenant TEXT, f TEXT, PRIMARY KEY(kind, kind_rev, id))`,
		`CREATE TABLE hist(kind TEXT, kind_rev INTEGER, id TEXT, rev INTEGER, tenant TEXT, op TEXT, f TEXT, PRIMARY KEY(kind, id, rev))`,
		`CREATE VIEW service AS SELECT id, rev, tenant,
  json_extract(f,'$.name') AS name,
  CASE WHEN json_type(f,'$.endpoint.http') IS NOT NULL THEN 'http'
       WHEN json_type(f,'$.endpoint.tcp')  IS NOT NULL THEN 'tcp'
       WHEN json_type(f,'$.endpoint.unix') IS NOT NULL THEN 'unix' END AS endpoint_case,
  json_extract(f,'$.endpoint.http.port')   AS endpoint_http_port,
  json_extract(f,'$.endpoint.http.path')   AS endpoint_http_path,
  json_extract(f,'$.endpoint.tcp.port')    AS endpoint_tcp_port,
  json_extract(f,'$.endpoint.unix.socket') AS endpoint_unix_socket
FROM obj WHERE kind='service' AND kind_rev=1`,
		`CREATE VIEW service_ports AS SELECT o.id AS service_id, p.key AS ord,
  json_extract(p.value,'$.name') AS name, json_extract(p.value,'$.port') AS port
FROM obj o, json_each(o.f,'$.ports') p WHERE o.kind='service' AND o.kind_rev=1`,
		`CREATE VIEW service_labels AS SELECT o.id AS service_id, l.key AS key, l.value AS value
FROM obj o, json_each(o.f,'$.labels') l WHERE o.kind='service' AND o.kind_rev=1`,
		`CREATE VIEW hv_service AS SELECT id, rev, tenant, op, json_extract(f,'$.name') AS name FROM hist WHERE kind='service' AND kind_rev=1`,
		`CREATE VIEW hv_service_ports AS SELECT h.id AS service_id, h.rev, p.key AS ord, json_extract(p.value,'$.name') AS name, json_extract(p.value,'$.port') AS port
FROM hist h, json_each(h.f,'$.ports') p WHERE h.kind='service' AND h.kind_rev=1`,
		`CREATE VIEW hv_service_labels AS SELECT h.id AS service_id, h.rev, l.key AS key, l.value AS value
FROM hist h, json_each(h.f,'$.labels') l WHERE h.kind='service' AND h.kind_rev=1`,
	},
}

func shapes(path string) {
	data := []svc{
		{"svc-a", "api", "http", 8080, "/v1", [][2]any{{"http", 8080}, {"metrics", 9090}}, [][2]string{{"team", "core"}, {"tier", "web"}}},
		{"svc-b", "db", "tcp", 5432, nil, [][2]any{{"pg", 5432}}, [][2]string{{"team", "data"}}},
		{"svc-c", "agent", "unix", "/run/agent.sock", nil, nil, [][2]string{{"team", "core"}}},
		{"svc-d", "web", "http", 80, "/", [][2]any{{"http", 80}, {"metrics", 9090}, {"admin", 8081}}, nil},
	}
	// second revision of svc-a: label team changes core -> platform, a port is removed
	a2 := data[0]
	a2.labels = [][2]string{{"team", "platform"}, {"tier", "web"}}
	a2.ports = [][2]any{{"http", 8080}}

	queries := []struct{ title, sql string }{
		{"union: every service with its endpoint", `SELECT name, endpoint_case, endpoint_http_port, endpoint_http_path, endpoint_tcp_port, endpoint_unix_socket FROM service ORDER BY name`},
		{"union: services serving HTTP on 8080", `SELECT name FROM service WHERE endpoint_case = 'http' AND endpoint_http_port = 8080`},
		{"list: ports in declared order", `SELECT s.name, p.ord, p.name AS port_name, p.port FROM service s JOIN service_ports p ON p.service_id = s.id ORDER BY s.name, p.ord`},
		{"list: services exposing a port named metrics", `SELECT s.name FROM service s WHERE EXISTS (SELECT 1 FROM service_ports p WHERE p.service_id = s.id AND p.name = 'metrics') ORDER BY 1`},
		{"map: services labelled team=core (a label selector)", `SELECT s.name FROM service s JOIN service_labels l ON l.service_id = s.id WHERE l.key = 'team' AND l.value = 'core' ORDER BY 1`},
		{"map: services without a team label", `SELECT name FROM service s WHERE NOT EXISTS (SELECT 1 FROM service_labels l WHERE l.service_id = s.id AND l.key = 'team') ORDER BY 1`},
		{"as-of: svc-a's labels and ports at rev 4 (before its change at rev 5)", `SELECT 'label' AS what, key AS k, value AS v FROM hv_service_labels WHERE service_id = 'svc-a' AND rev = (SELECT max(rev) FROM hv_service WHERE id = 'svc-a' AND rev <= 4)
UNION ALL
SELECT 'port', ord, name || ':' || port FROM hv_service_ports WHERE service_id = 'svc-a' AND rev = (SELECT max(rev) FROM hv_service WHERE id = 'svc-a' AND rev <= 4)`},
	}

	for _, lay := range []string{"A", "B"} {
		p := path + "." + lay
		os.Remove(p)
		db, err := sql.Open("sqlite", "file:"+p)
		must(err)
		db.SetMaxOpenConns(1)
		for _, s := range shapeDDL[lay] {
			exec(db, s)
		}
		var physRows int
		write := func(s svc, rev int) int {
			n := 0
			tx, _ := db.Begin()
			cnt := func(r sql.Result, err error) {
				must(err)
				k, _ := r.RowsAffected()
				n += int(k)
			}
			if lay == "A" {
				var hp, hpath, tp, us any
				switch s.epCase {
				case "http":
					hp, hpath = s.epA, s.epPath
				case "tcp":
					tp = s.epA
				case "unix":
					us = s.epA
				}
				cnt(tx.Exec(`INSERT INTO k_service_r1 VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET rev=excluded.rev, name=excluded.name, endpoint_case=excluded.endpoint_case, endpoint_http_port=excluded.endpoint_http_port, endpoint_http_path=excluded.endpoint_http_path, endpoint_tcp_port=excluded.endpoint_tcp_port, endpoint_unix_socket=excluded.endpoint_unix_socket`, s.id, rev, "t1", s.name, s.epCase, hp, hpath, tp, us))
				cnt(tx.Exec(`INSERT INTO h_service_r1 VALUES(?,?,?,?,?,?,?,?,?,?)`, s.id, rev, "t1", "put", s.name, s.epCase, hp, hpath, tp, us))
				cnt(tx.Exec(`DELETE FROM k_service_r1_ports WHERE service_id=?`, s.id))
				cnt(tx.Exec(`DELETE FROM k_service_r1_labels WHERE service_id=?`, s.id))
				for i, pt := range s.ports {
					cnt(tx.Exec(`INSERT INTO k_service_r1_ports VALUES(?,?,?,?)`, s.id, i, pt[0], pt[1]))
					cnt(tx.Exec(`INSERT INTO h_service_r1_ports VALUES(?,?,?,?,?)`, s.id, rev, i, pt[0], pt[1]))
				}
				for _, l := range s.labels {
					cnt(tx.Exec(`INSERT INTO k_service_r1_labels VALUES(?,?,?)`, s.id, l[0], l[1]))
					cnt(tx.Exec(`INSERT INTO h_service_r1_labels VALUES(?,?,?,?)`, s.id, rev, l[0], l[1]))
				}
			} else {
				f := svcJSON(s)
				cnt(tx.Exec(`INSERT INTO obj VALUES('service',1,?,?,?,?) ON CONFLICT DO UPDATE SET rev=excluded.rev, f=excluded.f`, s.id, rev, "t1", f))
				cnt(tx.Exec(`INSERT INTO hist VALUES('service',1,?,?,?,'put',?)`, s.id, rev, "t1", f))
			}
			must(tx.Commit())
			return n
		}
		for i, s := range data {
			physRows += write(s, i+1)
		}
		changeRows := write(a2, 5)
		report("\n## shapes layout %s\nphysical rows written: initial 4 services = %d; svc-a label change + port removal (rev 5) = %d", lay, physRows, changeRows)
		if lay == "B" {
			report("stored document for svc-a rev 5: %s", svcJSON(a2))
		}
		for _, q := range queries {
			report("### %s\n  SQL: %s\n%s", q.title, strings.ReplaceAll(q.sql, "\n", "\n       "), dumpRows(db, q.sql))
		}
		for _, q := range []string{queries[4].sql, queries[2].sql} {
			rows, err := db.Query("EXPLAIN QUERY PLAN " + q)
			must(err)
			var lines []string
			for rows.Next() {
				var a, b2, c int
				var d string
				rows.Scan(&a, &b2, &c, &d)
				lines = append(lines, d)
			}
			rows.Close()
			report("EQP %s: %s", q[:40], strings.Join(lines, " / "))
		}
		// the variant column type, and what a tenant can and cannot index
		report("typeof(endpoint_http_port) for svc-a: %s", strings.TrimSpace(dumpRows(db, `SELECT typeof(endpoint_http_port), typeof(endpoint_tcp_port) FROM service WHERE id='svc-a'`)))
		db.Close()
	}
}

// shapesScale times the label selector and a list filter with n services.
func shapesScale(path string, n int) {
	teams := []string{"core", "data", "web", "infra", "ml", "edge", "pay", "auth", "search", "ops"}
	for _, lay := range []string{"A", "B"} {
		p := path + ".scale." + lay
		os.Remove(p)
		os.Remove(p + "-wal")
		db, err := sql.Open("sqlite", "file:"+p+"?"+pragmas)
		must(err)
		db.SetMaxOpenConns(1)
		for _, s := range shapeDDL[lay] {
			exec(db, s)
		}
		r := newGen(sizes["tiny"], 5).r
		tx, _ := db.Begin()
		rows := 0
		for i := 0; i < n; i++ {
			s := svc{fmt.Sprintf("svc-%06d", i), fmt.Sprintf("app-%d", i), "http", 8000 + r.IntN(100), "/", nil, nil}
			for j := 0; j < 3; j++ {
				s.ports = append(s.ports, [2]any{[]string{"http", "metrics", "admin", "grpc"}[r.IntN(4)], 9000 + r.IntN(1000)})
			}
			s.labels = [][2]string{{"team", teams[r.IntN(len(teams))]}, {"tier", "web"}, {"env", "prod"}, {"owner", fmt.Sprintf("u%d", r.IntN(500))}, {"region", "r1"}}
			if lay == "A" {
				exec(tx, `INSERT INTO k_service_r1 VALUES(?,?,?,?,?,?,?,?,?)`, s.id, i, "t1", s.name, "http", s.epA, "/", nil, nil)
				rows++
				for k, pt := range s.ports {
					exec(tx, `INSERT INTO k_service_r1_ports VALUES(?,?,?,?)`, s.id, k, pt[0], pt[1])
					rows++
				}
				for _, l := range s.labels {
					exec(tx, `INSERT INTO k_service_r1_labels VALUES(?,?,?)`, s.id, l[0], l[1])
					rows++
				}
			} else {
				exec(tx, `INSERT INTO obj VALUES('service',1,?,?,?,?)`, s.id, i, "t1", svcJSON(s))
				rows++
			}
		}
		must(tx.Commit())
		exec(db, "ANALYZE")
		for _, q := range []struct{ name, sql string }{
			{"label selector team=X", `SELECT s.name FROM service s JOIN service_labels l ON l.service_id = s.id WHERE l.key = 'team' AND l.value = ?`},
			{"port named X", `SELECT s.name FROM service s WHERE EXISTS (SELECT 1 FROM service_ports p WHERE p.service_id = s.id AND p.name = ?)`},
			{"point with labels", `SELECT l.key, l.value FROM service_labels l WHERE l.service_id = ?`},
		} {
			var lat []time.Duration
			nr := 0
			for i := 0; i < 50; i++ {
				arg := any(teams[i%len(teams)])
				if strings.HasPrefix(q.name, "port") {
					arg = "grpc"
				}
				if strings.HasPrefix(q.name, "point") {
					arg = fmt.Sprintf("svc-%06d", r.IntN(n))
				}
				s := time.Now()
				k, _, err := runQuery(db, q.sql, []any{arg})
				must(err)
				lat = append(lat, time.Since(s))
				nr += k
			}
			st := summarize(lat)
			report("shapes-scale layout=%s services=%d physical_rows=%d q=%q p50_ms=%s p99_ms=%s avg_rows=%.0f", lay, n, rows, q.name, ms(st.p50), ms(st.p99), float64(nr)/50)
		}
		db.Close()
	}
}
