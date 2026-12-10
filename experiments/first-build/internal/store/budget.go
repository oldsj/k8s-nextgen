package store

import (
	"errors"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// DecisionTimes reads what a controller's decision budget is computed from
// (plans/controllers.md, slice 4): the running times, in ms, of the newest decision the
// controller has made about target and of its nth newest. have is how many of the two the
// store holds: 0 with no decision, 1 with fewer than n, 2 otherwise.
//
// It is one row of the read's budget. It walks n entries of the index by controller and
// target, newest first, and reads two rows of the log's times; it reads no decision record.
func (v *view) DecisionTimes(controller, target ident.ID, n int) (newest, nth int64, have int, err error) {
	if n < 1 {
		n = 1
	}
	const pick = `(SELECT running FROM store_log WHERE idx = (SELECT log_index FROM store_decisions INDEXED BY store_decisions_controller
		WHERE controller = ? AND target = ? ORDER BY gen DESC, log_index DESC LIMIT 1 OFFSET ?))`
	var first, last *int64
	err = v.row(`SELECT `+pick+`, `+pick, b(controller), b(target), 0, b(controller), b(target), n-1).Scan(&first, &last)
	if errors.Is(err, ErrNotFound) || errors.Is(err, member.ErrNoRows) {
		return 0, 0, 0, nil
	}
	if err != nil {
		return 0, 0, 0, err
	}
	if first != nil {
		newest, have = *first, 1
	}
	if last != nil && first != nil {
		nth, have = *last, 2
	}
	return newest, nth, have, nil
}
