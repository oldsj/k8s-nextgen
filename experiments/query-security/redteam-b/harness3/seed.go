package main

// The deterministic fixture. Physical schema, never shown to tenants.

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"time"
)

const forever = "9999-12-31T00:00:00Z"

const physicalSchema = `
CREATE TABLE tenants(path TEXT PRIMARY KEY, parent TEXT);
CREATE TABLE grants(actor TEXT, tenant TEXT, valid_from TEXT, valid_to TEXT);
CREATE TABLE kinds(kind_id INTEGER, owner_tenant TEXT, name TEXT, revision INTEGER, columns_json TEXT, valid_from TEXT, valid_to TEXT, PRIMARY KEY(kind_id, revision));
CREATE TABLE objects(id INTEGER, tenant TEXT, kind_id INTEGER, kind_rev INTEGER, name TEXT, fields_json TEXT, valid_from TEXT, valid_to TEXT);
CREATE INDEX objects_k ON objects(kind_id, tenant, valid_from);
CREATE INDEX objects_id ON objects(id, valid_from);
CREATE TABLE refs(from_id INTEGER, field TEXT, to_id INTEGER, valid_from TEXT, valid_to TEXT);
CREATE TABLE offers(object_id INTEGER, tenant TEXT, valid_from TEXT, valid_to TEXT);
CREATE INDEX refs_from ON refs(from_id, valid_from);
-- Fix round (F2): the referrer's tenant, kept by a trigger, so the reference
-- view can seek by tenant instead of scanning every tenant's references.
CREATE TABLE ref_owner(ref_rowid INTEGER PRIMARY KEY, from_tenant TEXT);
CREATE INDEX ref_owner_t ON ref_owner(from_tenant, ref_rowid);
CREATE TRIGGER refs_owner AFTER INSERT ON refs BEGIN
  INSERT INTO ref_owner VALUES(NEW.rowid, (SELECT tenant FROM objects WHERE id = NEW.from_id LIMIT 1));
END;
`

// schemaFor (second fix round, N1): by default objects is a WITHOUT ROWID
// table clustered on (tenant, kind_id, id, valid_from), so a tenant's rows
// share table pages only with that tenant's rows and a kind view reads its
// rows by a range of the primary key; objects_tv(tenant, id, ...) serves the
// reference checks.
// QS_LAYOUT=rowid seeds the layout the first two constructions were built on.
func schemaFor(layout string) string {
	if layout == "rowid" {
		return physicalSchema
	}
	return strings.Replace(physicalSchema,
		"CREATE TABLE objects(id INTEGER, tenant TEXT, kind_id INTEGER, kind_rev INTEGER, name TEXT, fields_json TEXT, valid_from TEXT, valid_to TEXT);",
		"CREATE TABLE objects(id INTEGER, tenant TEXT, kind_id INTEGER, kind_rev INTEGER, name TEXT, fields_json TEXT, valid_from TEXT, valid_to TEXT, PRIMARY KEY(tenant, kind_id, id, valid_from)) WITHOUT ROWID;\nCREATE INDEX objects_tv ON objects(tenant, id, valid_from, valid_to);", 1)
}

type seeder struct {
	tx  *sql.Tx
	err error
}

func (s *seeder) exec(q string, args ...any) {
	if s.err != nil {
		return
	}
	_, s.err = s.tx.Exec(q, args...)
}

func (s *seeder) obj(id int64, tenant string, kind, rev int, name string, fields map[string]any, from, to string) {
	b, _ := json.Marshal(fields)
	s.exec(`INSERT INTO objects VALUES(?,?,?,?,?,?,?,?)`, id, tenant, kind, rev, name, string(b), from, to)
}

func (s *seeder) kind(id int, owner, name string, rev int, cols []string, from, to string) {
	b, _ := json.Marshal(cols)
	s.exec(`INSERT INTO kinds VALUES(?,?,?,?,?,?,?)`, id, owner, name, rev, string(b), from, to)
}

func (s *seeder) ref(from int64, field string, to int64, vf, vt string) {
	s.exec(`INSERT INTO refs VALUES(?,?,?,?,?)`, from, field, to, vf, vt)
}

// Kind ids.
const (
	kWorkload  = 1
	kInstance  = 2
	kDiagnosis = 3
	kDatabase  = 4
	kWidgetA   = 5
	kWidgetB   = 6
)

func seed(path string) error {
	os.Remove(path)
	os.Remove(path + "-wal")
	os.Remove(path + "-shm")
	db, err := sql.Open("sqlite", "file:"+path)
	if err != nil {
		return err
	}
	defer db.Close()
	if _, err := db.Exec(schemaFor(os.Getenv("QS_LAYOUT"))); err != nil {
		return err
	}
	tx, err := db.BeginTx(context.Background(), nil)
	if err != nil {
		return err
	}
	s := &seeder{tx: tx}
	const t0 = "2026-11-01T00:00:00Z"
	s.exec(`INSERT INTO tenants VALUES('root',NULL),('root/a','root'),('root/b','root')`)
	s.exec(`INSERT INTO grants VALUES('ops','root',?,?),('alice','root/a',?,?),('bob','root/b',?,?),('bob','root/a','2026-11-30T00:00:00Z','2026-12-03T00:00:00Z')`,
		t0, forever, t0, forever, t0, forever)

	s.kind(kWorkload, "root", "workload", 1, []string{"image", "revision"}, t0, forever)
	s.kind(kInstance, "root", "instance", 1, []string{"workload", "revision", "state", "node"}, t0, forever)
	s.kind(kDiagnosis, "root", "diagnosis", 1, []string{"code", "target", "started_at", "ended_at"}, t0, forever)
	s.kind(kDatabase, "root", "database", 1, []string{"engine"}, t0, forever)
	const mig = "2026-12-02T01:00:00Z"
	s.kind(kWidgetA, "root/a", "widget", 1, []string{"colour"}, "2026-11-15T00:00:00Z", mig)
	s.kind(kWidgetA, "root/a", "widget", 2, []string{"color", "size"}, mig, forever)
	s.kind(kWidgetB, "root/b", "widget", 1, []string{"label", "secret_note"}, "2026-11-20T00:00:00Z", forever)

	// Workloads. api changes from revision 7 to 8 at Thu 03:25.
	const thu = "2026-12-03T"
	s.obj(101, "root/a", kWorkload, 1, "api", map[string]any{"image": "api:7", "revision": 7}, "2026-11-15T00:00:00Z", thu+"03:25:00Z")
	s.obj(101, "root/a", kWorkload, 1, "api", map[string]any{"image": "api:8", "revision": 8}, thu+"03:25:00Z", forever)
	s.obj(102, "root/a", kWorkload, 1, "web", map[string]any{"image": "web:3", "revision": 3}, "2026-11-15T00:00:00Z", forever)
	s.obj(201, "root/b", kWorkload, 1, "billing", map[string]any{"image": "billing:2", "revision": 2}, "2026-11-20T00:00:00Z", forever)
	// Databases: orders in root/b, offered to root/a; a canary in root.
	s.obj(211, "root/b", kDatabase, 1, "orders", map[string]any{"engine": "postgres"}, "2026-11-20T00:00:00Z", forever)
	s.obj(301, "root", kDatabase, 1, "CANARY-ROOT-1904", map[string]any{"engine": "postgres"}, t0, forever)
	s.exec(`INSERT INTO offers VALUES(211,'root/a','2026-11-20T00:00:00Z',?)`, forever)
	s.ref(101, "database", 211, "2026-11-15T00:00:00Z", forever)
	s.ref(201, "database", 211, "2026-11-20T00:00:00Z", forever)
	// Widgets: root/a's migrates rev 1 -> 2 (colour -> color, size added).
	s.obj(121, "root/a", kWidgetA, 1, "w1", map[string]any{"colour": "red"}, "2026-11-15T00:00:00Z", mig)
	s.obj(121, "root/a", kWidgetA, 2, "w1", map[string]any{"color": "red", "size": 3}, mig, forever)
	s.obj(221, "root/b", kWidgetB, 1, "wb1", map[string]any{"label": "b", "secret_note": "CANARY-B-7731"}, "2026-11-20T00:00:00Z", forever)
	// Diagnoses: R0102 on api and web from Tue 09:00, open; web had one Mon, closed.
	refd := map[int64]bool{}
	diag := func(id int64, tenant string, target int64, code, start string, end any, from, to string) {
		s.obj(id, tenant, kDiagnosis, 1, fmt.Sprintf("d%d", id), map[string]any{"code": code, "target": target, "started_at": start, "ended_at": end}, from, to)
		if !refd[id] {
			refd[id] = true
			s.ref(id, "target", target, from, forever)
		}
	}
	diag(131, "root/a", 101, "R0102", "2026-12-01T09:00:00Z", nil, "2026-12-01T09:00:00Z", forever)
	diag(132, "root/a", 102, "R0102", "2026-12-01T09:00:00Z", nil, "2026-12-01T09:00:00Z", forever)
	diag(133, "root/a", 102, "R0102", "2026-11-30T08:00:00Z", nil, "2026-11-30T08:00:00Z", "2026-11-30T12:00:00Z")
	diag(133, "root/a", 102, "R0102", "2026-11-30T08:00:00Z", "2026-11-30T12:00:00Z", "2026-11-30T12:00:00Z", forever)
	diag(231, "root/b", 201, "R0102", "2026-12-01T10:00:00Z", nil, "2026-12-01T10:00:00Z", forever)
	// Instances of api: revision 7 running across Thu 03:00, revision 8 from 03:30.
	inst := func(id int64, tenant string, wl int64, name string, rev int, state, node, from, to string) {
		s.obj(id, tenant, kInstance, 1, name, map[string]any{"workload": wl, "revision": rev, "state": state, "node": node}, from, to)
	}
	inst(141, "root/a", 101, "api-7-a", 7, "running", "n1", "2026-12-02T20:00:00Z", thu+"03:40:00Z")
	inst(141, "root/a", 101, "api-7-a", 7, "stopped", "n1", thu+"03:40:00Z", forever)
	inst(142, "root/a", 101, "api-7-b", 7, "running", "n2", "2026-12-02T20:00:00Z", thu+"03:41:00Z")
	inst(142, "root/a", 101, "api-7-b", 7, "stopped", "n2", thu+"03:41:00Z", forever)
	inst(143, "root/a", 101, "api-8-a", 8, "running", "n1", thu+"03:30:00Z", forever)
	inst(241, "root/b", 201, "billing-2-a", 2, "running", "n3", "2026-11-20T00:00:00Z", forever)
	// Filler: 50,000 current instance rows in root/a, 5,000 in root/b.
	base := time.Date(2026, 11, 30, 0, 0, 0, 0, time.UTC)
	for i := 0; i < 55000; i++ {
		tenant, wl := "root/a", int64(102)
		if i >= 50000 {
			tenant, wl = "root/b", 201
		}
		from := base.Add(time.Duration(i) * time.Second).Format(time.RFC3339)
		inst(int64(100000+i), tenant, wl, fmt.Sprintf("filler-%d", i), 1, "stopped", fmt.Sprintf("n%d", i%7), from, forever)
	}
	if s.err != nil {
		tx.Rollback()
		return s.err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	_, err = db.Exec(`ANALYZE`)
	return err
}
