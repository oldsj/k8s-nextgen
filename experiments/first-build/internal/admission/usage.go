package admission

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// CodeNoUsage refuses a store whose usage does not count from its bootstrap
// (plans/write-budgets.md, slice 1).
const CodeNoUsage = "P0521"

// usageRefusal is why this build refuses the store at start, or nil: its usage must count from
// its bootstrap, so that every member and every rebuild reach the same figures. A store made
// before usage was counted has no usage tables. Its figures would depend on how its database
// was made: from a log snapshot, from the start of the log, or kept from the last stop. bootstrap
// is the store's bootstrap index. The second result is an error reading the store.
func usageRefusal(v store.View, root ident.ID, bootstrap uint64) (refusal, err error) {
	u, err := v.Usage(root)
	if err != nil {
		return nil, err
	}
	switch {
	case u.From.I == 0:
		return fmt.Errorf("this store was made before usage was counted: its database has no usage tables, and this build counts usage from the bootstrap only (%s); start this build on a new directory, or start the store with the build that made it", CodeNoUsage), nil
	case u.From.I != bootstrap:
		return fmt.Errorf("this store's usage counts from index %s, not from its bootstrap at index %d: it was made before usage was counted, and this build counts usage from the bootstrap only (%s); start this build on a new directory", u.From, bootstrap, CodeNoUsage), nil
	}
	// Write budgets (plans/write-budgets.md, slice 2). Release 4 had builds from before usage
	// was counted, which open a release 4 store and write without charging it. So a store at
	// cluster version 4 or below may hold entries no usage row or level counts, whatever its
	// tables say, and a store is served only if it was made at release 5 or later, with the
	// budget tables its bootstrap makes. A release 4 build refuses a release 5 store (P0506).
	cv, err := v.ClusterVersion()
	if err != nil {
		return nil, err
	}
	if cv < BudgetsRelease {
		return fmt.Errorf("this store is at cluster version %d, below %d: a build of release %d from before usage was counted may have written it without charging, and this build counts usage and keeps write budgets from the bootstrap only (%s); start this build on a new directory, or start the store with the build that made it", cv, BudgetsRelease, cv, CodeNoUsage), nil
	}
	bg, err := v.Budgets(root)
	if err != nil {
		return nil, err
	}
	if !bg.Kept {
		return fmt.Errorf("this store was made before write budgets were kept: its database has no budget tables, and this build keeps them from the bootstrap only (%s); start this build on a new directory, or start the store with the build that made it", CodeNoUsage), nil
	}
	return nil, nil
}

// BudgetsRelease is the first release whose stores count usage and keep write budgets from
// the bootstrap in every build.
const BudgetsRelease = 5
