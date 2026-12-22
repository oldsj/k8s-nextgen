package agent

// The order of a replacement while the instance's current execution runs
// (plans/one-application.md, slice U, decision 9). The next generation prepares first: its
// declared files, the pull, the unpack and the check that it does not run as root, none of which
// needs anything the running instance holds. Only then are the earlier generations asked to
// stop, and only once each has ended does the next one make its volumes, namespace and sandbox
// and start: a Pinned volume has one writer. A preparation that fails hands over all the same,
// so the failure is reported only after the earlier generations have ended: the control plane
// counts an end of the newest generation as nothing running (a hold, a retirement), and the
// report carries one execution for each instance. This file touches no session and no machine,
// so its test runs anywhere (handover_test.go); the agent's side is exe.go's start and
// handOver, and agent.go's assign.

// prepareThenReplace runs prepare while the earlier generations still run, then handOver, which
// is given prepare's error, asks them to stop and gives each one's done channel, then waits for
// every one of them. It returns prepare's error, and stopped when handOver found the execution
// told to stop: then it took over nothing, and it still returns only once the earlier
// generations it gave are gone.
func prepareThenReplace(prepare func() error, handOver func(error) (earlier []<-chan struct{}, stopped bool)) (stopped bool, err error) {
	err = prepare()
	earlier, stopped := handOver(err)
	for _, c := range earlier {
		<-c
	}
	return stopped, err
}
