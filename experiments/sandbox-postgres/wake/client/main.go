// wake-client: pgx connect plus select 1; prints milliseconds from dial to answer.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/jackc/pgx/v5"
)

func main() {
	dsn := flag.String("dsn", "postgres://postgres@10.77.1.2:5432/postgres?sslmode=disable&connect_timeout=30", "")
	flag.Parse()
	ctx := context.Background()
	t := time.Now()
	c, err := pgx.Connect(ctx, *dsn)
	if err != nil {
		fmt.Printf("ms=%.1f error=%q\n", float64(time.Since(t).Microseconds())/1000, err.Error())
		os.Exit(1)
	}
	tc := time.Since(t)
	var one int
	if err := c.QueryRow(ctx, "select 1").Scan(&one); err != nil {
		fmt.Printf("ms=%.1f error=%q\n", float64(time.Since(t).Microseconds())/1000, err.Error())
		os.Exit(1)
	}
	fmt.Printf("ms=%.1f connect_ms=%.1f\n", float64(time.Since(t).Microseconds())/1000, float64(tc.Microseconds())/1000)
	c.Close(ctx)
}
