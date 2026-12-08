package main

import (
	"database/sql"
	"flag"
	"log"
	"os"
	"strings"
	"time"
)

func openReader(path string) *sql.DB {
	db, err := sql.Open(driverName, path)
	if err != nil {
		log.Fatal(err)
	}
	db.SetMaxOpenConns(16)
	return db
}

func main() {
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	if len(os.Args) < 2 {
		log.Fatal("usage: storespike seed|member|droptime ...")
	}
	fs := flag.NewFlagSet(os.Args[1], flag.ExitOnError)
	var o Opts
	var peers string
	id := fs.Uint64("id", 1, "raft id")
	fs.StringVar(&peers, "peers", "127.0.0.1:7001", "comma-separated peer addresses, in id order")
	fs.StringVar(&o.DB, "db", "/data/run/store.db", "database file")
	fs.StringVar(&o.RaftDir, "raft", "/data/run/raft", "raft log directory")
	fs.StringVar(&o.Sync, "sync", "NORMAL", "synchronous pragma")
	fs.StringVar(&o.Scenario, "scenario", "steps", "steps|b2|b3|b4|b6")
	fs.StringVar(&o.Steps, "steps", "2000:60", "rate:seconds,...")
	fs.Float64Var(&o.Rate, "rate", 500, "background decision rate")
	fs.DurationVar(&o.Dur, "dur", 60*time.Second, "duration")
	fs.StringVar(&o.Run, "run", "run", "run name")
	fs.StringVar(&o.Size, "size", "5k", "homelab|5k")
	fs.Uint64Var(&o.PartSize, "part", 50000, "history partition size in revisions")
	fs.IntVar(&o.Keep, "keep", 12, "partitions kept (b6)")
	fs.StringVar(&o.Mig, "mig", "one", "one|chunk|cmd|chunk-same")
	fs.StringVar(&o.DKind, "dkind", "instance", "kind decisions write")
	fs.DurationVar(&o.Deadline, "deadline", 0, "hard exit after")
	fs.IntVar(&o.Subs, "subs", 0, "subscribers (b4)")
	fs.Uint64Var(&o.Gen, "gen", 1, "b8: member that runs the generator (never the leader)")
	fs.Float64Var(&o.AsOfRate, "asof", 0, "as-of queries per second (b4)")
	fs.DurationVar(&o.LongRead, "longread", 0, "long reader length (b4)")
	fs.DurationVar(&o.ReaderCap, "readercap", 0, "reader age cap (b4); 0 = none")
	fs.BoolVar(&o.Backup, "backup", false, "VACUUM INTO backup during b4")
	fs.StringVar(&o.Ckpt, "ckpt", "bg", "bg (background PASSIVE checkpoints every 1 s) | auto (SQLite default autocheckpoint in the writer)")
	fs.StringVar(&o.Trace, "trace", "", "per-entry timing trace CSV (leader)")
	fs.DurationVar(&simFsync, "fsyncsim", 0, "replace the raft log fsync by a sleep of this length")
	fs.BoolVar(&applyFirst, "applyfirst", false, "hand committed entries to apply before this Ready's fsync")
	fs.BoolVar(&sendFirst, "sendfirst", false, "leader sends messages before its own fsync")
	size := fs.String("seedsize", "5k", "seed size")
	out := fs.String("out", "/data/seed/5k.db", "seed output")
	rows := fs.String("rows", "50000,500000,2000000", "droptime sizes")
	fs.Parse(os.Args[2:])
	o.ID = *id
	o.Peers = strings.Split(peers, ",")
	switch os.Args[1] {
	case "seed":
		seedCmd(*size, *out)
	case "member":
		memberCmd(o)
	case "droptime":
		dropTimeCmd(o.DB, o.Sync, *rows)
	default:
		log.Fatal("unknown subcommand")
	}
}
