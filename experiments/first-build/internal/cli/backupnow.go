package cli

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/api"
)

// BackupNowUsage is `backup now`'s usage.
const BackupNowUsage = "backup now VOLUME... [--tenant T] [--timeout D] | backup now --store [--timeout D]   (a backup of each volume's set now, or of the store; prints each backup's identifier and time. Exits 0 when done, 1 when a run failed, 2 when refused, 6 when --timeout passed first, 10 minutes by default)"

// askPollEvery is how often `backup now` reads how far its ask is.
const askPollEvery = 500 * time.Millisecond

// BackupNow is `nextgen backup now` (plans/release-13.md, slice N; decisions 10 to 13).
//
// With volumes, it asks the control plane for a backup now of each volume's backup set and
// prints the set. The ask is held in memory and changes no declared object: controller:backups
// orders the run, and its decision names who asked. A run already in flight was ordered before
// the ask, so a second follows it. The command waits, then prints each volume's backup
// identifier and the time it was taken, and whether the set was taken at one instant. A refusal
// (P0526: under a hold, during a volume restore, with no target, with backup off, before a node
// has made the volume) is printed and nothing is held. When the control plane no longer holds
// the ask, as after a restart, it asks again.
//
// With --store, it asks for the store's own backup: the server writes backup.request beside
// the store, a systemd path unit starts the store's backup unit
// (scripts/home-trial/nextgen-backup-request.path), and the command waits for backup.last to
// name a run that ended after the ask, and prints its time and identifier, or its line.
func BackupNow(args []string) int {
	fs := flag.NewFlagSet("backup now", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root); default: the credential's tenant")
	storeOnly := fs.Bool("store", false, "the store's own backup, in place of volumes")
	timeout := fs.Duration("timeout", api.DefaultAskLife, "how long to wait for the backups; the ask lapses then")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err == nil && !*storeOnly {
		err = cf.defaultTenant(tenant)
	}
	if err != nil || *timeout <= 0 || *storeOnly == (len(pos) > 0) || !*storeOnly && *tenant == "" {
		return usageErr("backup now", "usage: "+BackupNowUsage)
	}
	for i, n := range pos {
		if slices.Contains(pos[:i], n) {
			return usageErr("backup now", fmt.Sprintf("volume %s is named twice", n))
		}
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	deadline := time.Now().Add(*timeout)
	if *storeOnly {
		return storeBackupNow(cx, c, deadline, *timeout)
	}
	return volumesBackupNow(cx, c, TenantPath(*tenant), pos, deadline, *timeout)
}

// stampOf is a time as the command prints it: RFC 3339 in UTC, to the millisecond.
func stampOf(t time.Time) string { return t.UTC().Format("2006-01-02T15:04:05.000Z07:00") }

// pause waits d, or until cx ends; it says whether cx ended.
func pause(cx context.Context, d time.Duration) bool {
	select {
	case <-cx.Done():
		return true
	case <-time.After(d):
		return false
	}
}

func volumesBackupNow(cx context.Context, c *api.Client, tenant string, names []string, deadline time.Time, timeout time.Duration) int {
	ask := func() (api.BackupNowReply, error) {
		left := max(time.Until(deadline), time.Second)
		return c.BackupNow(cx, tenant, api.BackupNowRequest{Volumes: names, TimeoutMs: left.Milliseconds()})
	}
	rep, err := ask()
	if err != nil {
		return fail(err)
	}
	printAsk(rep)
	silent := false
	for {
		switch ended, failed := askEnded(rep); {
		case ended && failed:
			printAskResult(rep)
			return ExitError
		case ended:
			printAskResult(rep)
			return ExitOK
		}
		if !time.Now().Before(deadline) {
			for _, v := range rep.Volumes {
				if v.State == "waiting" {
					fmt.Fprintf(Out, "%s: no backup since the ask yet\n", v.Name)
				}
			}
			fmt.Fprintf(Out, "the wait ended after %s: the ask lapses now, and a run already ordered goes on\n", timeout)
			return ExitStillProgressing
		}
		if pause(cx, askPollEvery) {
			fmt.Fprintln(Err, "nextgen backup now: stopped; the ask lapses at", stampOf(rep.Until))
			return ExitError
		}
		st, err := c.BackupNowState(cx, tenant, rep.Ask)
		var se *api.StatusError
		switch {
		case err == nil:
			if silent {
				fmt.Fprintln(Out, "the control plane answers again")
				silent = false
			}
			rep = st
		case errors.As(err, &se) && se.Code == 404:
			fmt.Fprintf(Out, "the control plane no longer holds ask %s (it was started again, or the ask lapsed): asking again\n", rep.Ask)
			if rep, err = ask(); err != nil {
				return fail(err)
			}
			silent = false
			printAsk(rep)
		case errors.Is(err, api.ErrConnection):
			if !silent {
				fmt.Fprintf(Out, "the control plane does not answer: trying again until %s\n", stampOf(deadline))
				silent = true
			}
		default:
			return fail(err) // a refusal since the ask, P0526: printed, exit 2
		}
	}
}

// askEnded says whether every volume of the ask is done or failed, and whether one failed.
func askEnded(rep api.BackupNowReply) (ended, failed bool) {
	for _, v := range rep.Volumes {
		switch v.State {
		case "done":
		case "failed":
			failed = true
		default:
			return false, false
		}
	}
	return len(rep.Volumes) > 0, failed
}

// printAsk prints the ask taken: who, when, and the volumes it backs up, with their nodes.
func printAsk(rep api.BackupNowReply) {
	var named, all, nodes []string
	for _, v := range rep.Volumes {
		all = append(all, v.Name)
		if v.Named {
			named = append(named, v.Name)
		}
		if v.Node != "" && !slices.Contains(nodes, v.Node) {
			nodes = append(nodes, v.Node)
		}
	}
	slices.Sort(nodes)
	fmt.Fprintf(Out, "asked for a backup now of %s, by %s at %s (ask %s; held until %s)\n", strings.Join(named, ", "), rep.By, stampOf(rep.At), rep.Ask, stampOf(rep.Until))
	switch {
	case len(all) == 1:
		fmt.Fprintf(Out, "%s is backed up alone, on node %s\n", all[0], orNoNode(nodes))
	case len(nodes) > 1:
		fmt.Fprintf(Out, "its backup set: %s; the set spans nodes %s: each node's part is backed up at its own instant, not one\n", strings.Join(all, ", "), strings.Join(nodes, " and "))
	default:
		fmt.Fprintf(Out, "its backup set: %s, on node %s, backed up together\n", strings.Join(all, ", "), orNoNode(nodes))
	}
}

func orNoNode(nodes []string) string {
	if len(nodes) == 0 {
		return "none yet"
	}
	return strings.Join(nodes, " and ")
}

// printAskResult prints each volume's backup and time, or its run's line, and then whether the
// set was taken at one instant: for every volume only when each has a backup of that time, and
// otherwise naming those that have it and those that do not.
func printAskResult(rep api.BackupNowReply) {
	var times, done, without []string
	for _, v := range rep.Volumes {
		if v.State != "done" {
			fmt.Fprintf(Out, "%s: the run failed: %s\n", v.Name, v.Error)
			without = append(without, v.Name)
			continue
		}
		done = append(done, v.Name)
		in := ""
		if v.Set != "" {
			in = " in set " + v.Set
		}
		fmt.Fprintf(Out, "%s: backup %s taken %s%s\n", v.Name, v.Backup, v.TakenAt, in)
		if !slices.Contains(times, v.TakenAt) {
			times = append(times, v.TakenAt)
		}
	}
	switch {
	case len(times) == 1 && len(without) == 0 && len(rep.Volumes) > 1:
		fmt.Fprintf(Out, "one time: %s, for every volume\n", times[0])
	case len(times) == 1 && len(without) > 0:
		has := "has"
		if len(without) > 1 {
			has = "have"
		}
		fmt.Fprintf(Out, "one time: %s, for %s only; %s %s no backup of that time\n", times[0], strings.Join(done, ", "), strings.Join(without, ", "), has)
	case len(times) > 1:
		slices.Sort(times)
		fmt.Fprintf(Out, "not one instant: %s\n", strings.Join(times, ", "))
	}
}

func storeBackupNow(cx context.Context, c *api.Client, deadline time.Time, timeout time.Duration) int {
	rep, err := c.StoreBackupNow(cx)
	if err != nil {
		return fail(err)
	}
	fmt.Fprintf(Out, "asked for the store's own backup, by %s at %s: backup.request is written beside the store, for the store's backup unit\n", rep.By, stampOf(rep.At))
	silent := false
	for {
		if t, err := time.Parse(time.RFC3339Nano, rep.Last.Time); err == nil && rep.Found && t.After(rep.At) {
			if rep.Last.OK {
				fmt.Fprintf(Out, "the store's backup %s is at the target, taken %s (backup.last)\n", rep.Last.ID, rep.Last.Time)
				return ExitOK
			}
			fmt.Fprintf(Out, "the store's backup failed at %s: %s (backup.last)\n", rep.Last.Time, rep.Last.Error)
			return ExitError
		}
		if !time.Now().Before(deadline) {
			fmt.Fprintf(Out, "backup.last names no run that ended after the ask within %s: the request stays beside the store until the store's backup unit runs (systemctl status nextgen-backup-request.path nextgen-backup.service)\n", timeout)
			return ExitStillProgressing
		}
		if pause(cx, askPollEvery) {
			fmt.Fprintln(Err, "nextgen backup now: stopped; the request stays beside the store")
			return ExitError
		}
		st, err := c.StoreBackupState(cx)
		switch {
		case err == nil:
			silent = false
			rep.Found, rep.Error, rep.Last = st.Found, st.Error, st.Last
		case errors.Is(err, api.ErrConnection):
			if !silent {
				fmt.Fprintf(Out, "the control plane does not answer: trying again until %s\n", stampOf(deadline))
				silent = true
			}
		default:
			return fail(err)
		}
	}
}
