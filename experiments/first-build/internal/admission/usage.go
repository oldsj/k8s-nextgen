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
	return nil, nil
}
