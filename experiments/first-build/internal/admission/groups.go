package admission

import (
	"fmt"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// A route narrowed to groups (plans/home-cluster.md, 1.3). A signed-in route may list groups;
// the gateway then admits a signed-in person only if the provider's groups claim lists them in
// one of them. Plan refuses groups on a route that is not signed-in (P0524), and each group the
// gateway could never match (P0104): the gateway takes a person's groups only when each is 1
// to 128 bytes of UTF-8 with no control character, no comma and no space at either end, and at
// most 64 of them (internal/agent/gateway, oidc.go), so a route's groups follow the same rule.

// CodeGroupsWho refuses groups on a route whose who is not signed-in.
const CodeGroupsWho = "P0524"

const (
	maxRouteGroups = 64  // groups on one route: as many as the gateway takes from one person
	maxGroupBytes  = 128 // bytes in one group name: the seed's max_len and the gateway's limit
)

// checkRouteGroups refuses a route's groups that plan does not take, and returns them.
func (e *edge) checkRouteGroups(pd *pending) []string {
	name, o := pd.row.Name, pd.object()
	groups := []string{}
	view.FJSON(pd.kr, o, kinds.RouteGroups, &groups)
	if len(groups) == 0 {
		return nil
	}
	bad := func(field, format string, a ...any) {
		e.rejected[name] = true
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: field, Message: fmt.Sprintf(format, a...)})
	}
	if who := view.FStr(pd.kr, o, kinds.RouteWho); who != "signed-in" {
		e.rejected[name] = true
		e.reject(kinds.Rejection{Code: CodeGroupsWho, Object: name, Field: "groups",
			Message: fmt.Sprintf("groups narrow a signed-in route to some of the people the identity provider signs in, and this route's who is %s: set who to signed-in, or remove groups", who)})
	}
	if len(groups) > maxRouteGroups {
		bad("groups", "a route lists at most %d groups, got %d", maxRouteGroups, len(groups))
	}
	for i, g := range groups {
		if why := groupProblem(g); why != "" {
			bad(fmt.Sprintf("groups[%d]", i), "%s; the gateway could never match it", why)
			continue
		}
		if j := slices.Index(groups, g); j < i {
			bad(fmt.Sprintf("groups[%d]", i), "the group is listed twice, at %d and %d", j, i)
		}
	}
	return groups
}

// groupProblem says why a group name is one the gateway never takes from a provider, or "".
// The text names no group.
func groupProblem(g string) string {
	switch {
	case g == "":
		return "a group name is empty"
	case len(g) > maxGroupBytes:
		return fmt.Sprintf("a group name is at most %d bytes, got %d", maxGroupBytes, len(g))
	case !utf8.ValidString(g):
		return "a group name is not valid UTF-8"
	case g[0] == ' ' || g[len(g)-1] == ' ':
		return "a group name has a space at either end"
	case strings.Contains(g, ","):
		return "a group name has a comma, which the app's groups header separates them by"
	}
	for i := 0; i < len(g); i++ {
		if g[i] < 0x20 || g[i] == 0x7f {
			return "a group name has a control character"
		}
	}
	return ""
}
