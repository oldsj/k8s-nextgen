package cli

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// BackupContinueUsage is `backup continue`'s usage.
const BackupContinueUsage = "backup continue --store ID [--plan] [--request-id ID]"

// BackupContinue is `nextgen backup continue --store ID` (plans/lose-the-machine.md, L6): this
// store carries on from the earlier store ID's backups at the target. It is one changeset in the
// root tenant, a put of the backup target with continues set to ID and every other field as it
// is. Its plan names every volume it lets write (admission/frombackup.go); it is printed, and
// the changeset applied unless --plan is given. ID is the store an open R0308 names.
func BackupContinue(args []string) int {
	fs := flag.NewFlagSet("backup continue", flag.ContinueOnError)
	wf := newWriteFlags(fs)
	storeID := fs.String("store", "", "the earlier store's identity, as R0308 names it")
	planOnly := fs.Bool("plan", false, "show the plan and write nothing")
	pos, err := wf.parse(fs, args)
	if err != nil || len(pos) != 0 || *storeID == "" || *wf.file != "" || *wf.approval != "" {
		return wf.usage("backup continue", err, "usage: "+BackupContinueUsage)
	}
	*wf.tenant = kinds.RootTenant // the target lives in the root tenant
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	o, err := c.Object(cx, kinds.RootTenant, "backup_target", "default")
	cancel()
	if err != nil {
		return fail(fmt.Errorf("the backup target: %w", err))
	}
	fields := map[string]json.RawMessage{}
	for _, f := range o.Fields {
		switch f.Name {
		case "protocol", "address", "ca":
			fields[f.Name] = f.Value
		case "credential": // a reference: the secret's name, as it was written
			var ref struct {
				Name string `json:"name"`
			}
			if json.Unmarshal(f.Value, &ref) == nil && ref.Name != "" {
				fields[f.Name], _ = json.Marshal(ref.Name)
			} else {
				fields[f.Name] = f.Value
			}
		}
	}
	fields["continues"], _ = json.Marshal(*storeID)
	cs := admission.Changeset{Changes: []admission.Change{{Op: "put", Kind: "backup_target", Name: "default", Fields: fields}}}
	if code, ok := planShown(wf, cs); !ok || *planOnly {
		return code
	}
	req := admission.ApplyRequest{Tenant: kinds.RootTenant, Changeset: &cs}
	if req.RequestID, err = parseID(*wf.requestID, "request-id"); err != nil {
		return usageErr("backup continue", err.Error())
	}
	return send(wf, func(ctx context.Context, c clientAPI) (admission.Result, error) { return c.Apply(ctx, req) })
}
