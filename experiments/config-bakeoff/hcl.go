package main

// hcl.go: the HCL host.
//
// HCL is a syntax and an expression evaluator; everything else is the host's.
// From schema.json the host builds, at run time:
//   - one block type per kind:      workload "api" { ... }
//   - the arguments each block may have (hcl.BodySchema), so HCL itself
//     rejects an unknown or missing argument
//   - one variable per kind holding a reference to every object of that kind:
//     workload.ledger, secret.db-creds
// The host also invents and implements the reuse and layering constructs,
// because HCL has none of its own:
//   - locals { name = value }        named values, read as local.name
//   - defaults = <object>            inside a block: fields to start from
//   - patch "<kind>" { field = expr } applied to every object of the kind,
//     with `self` bound to the object's fields
// Types, constraints and defaults are check.go's.

import (
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/hashicorp/hcl/v2"
	"github.com/hashicorp/hcl/v2/hclparse"
	"github.com/zclconf/go-cty/cty"
	"github.com/zclconf/go-cty/cty/function"
	"github.com/zclconf/go-cty/cty/function/stdlib"
)

// hclObject is an object being built, with where it was declared.
type hclObject struct {
	obj   *Object
	kind  *Kind
	block *hcl.Block
}

func refValue(r Ref) cty.Value {
	inner := map[string]cty.Value{"kind": cty.StringVal(r.Kind), "name": cty.StringVal(r.Name)}
	if r.Key != "" {
		inner["key"] = cty.StringVal(r.Key)
	}
	return cty.ObjectVal(map[string]cty.Value{"ref": cty.ObjectVal(inner)})
}

// fromCty turns an evaluated HCL value into the neutral form check.go expects.
func fromCty(v cty.Value) (any, error) {
	if !v.IsKnown() {
		return nil, fmt.Errorf("value is not known")
	}
	if v.IsNull() {
		return nil, nil
	}
	t := v.Type()
	switch {
	case t == cty.String:
		return v.AsString(), nil
	case t == cty.Bool:
		return v.True(), nil
	case t == cty.Number:
		f := v.AsBigFloat()
		if f.IsInt() {
			n, _ := f.Int64()
			return n, nil
		}
		n, _ := f.Float64()
		return n, nil
	case t.IsObjectType() || t.IsMapType():
		// An object of exactly the shape {ref = {kind, name[, key]}} is a reference.
		if t.IsObjectType() && len(t.AttributeTypes()) == 1 && t.HasAttribute("ref") {
			if inner := v.GetAttr("ref"); inner.Type().IsObjectType() && inner.Type().HasAttribute("kind") && inner.Type().HasAttribute("name") {
				r := Ref{Kind: inner.GetAttr("kind").AsString(), Name: inner.GetAttr("name").AsString()}
				if inner.Type().HasAttribute("key") {
					r.Key = inner.GetAttr("key").AsString()
				}
				return r, nil
			}
		}
		out := map[string]any{}
		for k, item := range v.AsValueMap() {
			x, err := fromCty(item)
			if err != nil {
				return nil, err
			}
			out[k] = x
		}
		return out, nil
	case t.IsTupleType() || t.IsListType() || t.IsSetType():
		out := []any{}
		for _, item := range v.AsValueSlice() {
			x, err := fromCty(item)
			if err != nil {
				return nil, err
			}
			out = append(out, x)
		}
		return out, nil
	}
	return nil, fmt.Errorf("a %s cannot be used as a field value", t.FriendlyName())
}

// toCty is the other direction, so that a patch can read self.replicas.
func toCty(v any) cty.Value {
	switch v := v.(type) {
	case string:
		return cty.StringVal(v)
	case int64:
		return cty.NumberIntVal(v)
	case Ref:
		return refValue(v)
	case []any:
		if len(v) == 0 {
			return cty.EmptyTupleVal
		}
		items := make([]cty.Value, len(v))
		for i, x := range v {
			items[i] = toCty(x)
		}
		return cty.TupleVal(items)
	case map[string]any:
		if len(v) == 0 {
			return cty.EmptyObjectVal
		}
		items := make(map[string]cty.Value, len(v))
		for k, x := range v {
			items[k] = toCty(x)
		}
		return cty.ObjectVal(items)
	}
	return cty.NilVal
}

// keyFunc is key(secret.db-creds, "password"): a reference to one key.
var keyFunc = function.New(&function.Spec{
	Params: []function.Parameter{
		{Name: "object", Type: cty.DynamicPseudoType},
		{Name: "key", Type: cty.String},
	},
	Type: function.StaticReturnType(cty.DynamicPseudoType),
	Impl: func(args []cty.Value, _ cty.Type) (cty.Value, error) {
		r, err := fromCty(args[0])
		ref, ok := r.(Ref)
		if err != nil || !ok {
			return cty.NilVal, function.NewArgErrorf(0, "must be a reference to an object, such as secret.db-creds")
		}
		ref.Key = args[1].AsString()
		return refValue(ref), nil
	},
})

// fieldDiag wraps one of check.go's rejections as an HCL diagnostic, so that
// it is printed with the same source snippet as HCL's own errors.
func fieldDiag(e *FieldError, subject hcl.Range) *hcl.Diagnostic {
	return &hcl.Diagnostic{
		Severity: hcl.DiagError,
		Summary:  "Value rejected by kind " + e.Kind,
		Detail:   e.Error(),
		Subject:  &subject,
	}
}

func evalHCL(s *Schema, files []string) ([]*Object, hcl.Diagnostics, *hclparse.Parser) {
	parser := hclparse.NewParser()
	var diags hcl.Diagnostics

	// The top-level blocks: one per kind, plus the host's own locals and patch.
	rootSchema := &hcl.BodySchema{Blocks: []hcl.BlockHeaderSchema{
		{Type: "locals"},
		{Type: "patch", LabelNames: []string{"kind"}},
	}}
	kindOfBlock := map[string]*Kind{}
	for _, k := range s.Kinds {
		blockType := strings.ToLower(k.Name)
		kindOfBlock[blockType] = k
		rootSchema.Blocks = append(rootSchema.Blocks, hcl.BlockHeaderSchema{Type: blockType, LabelNames: []string{"name"}})
	}

	var blocks hcl.Blocks
	for _, path := range files {
		f, d := parser.ParseHCLFile(path)
		diags = append(diags, d...)
		if d.HasErrors() {
			continue
		}
		content, d := f.Body.Content(rootSchema)
		diags = append(diags, d...)
		blocks = append(blocks, content.Blocks...)
	}
	if diags.HasErrors() {
		return nil, diags, parser
	}

	// Pass 1: find every object, so that references can be offered as
	// variables before any block body is evaluated. Order does not matter.
	var objects []*hclObject
	byKey := map[string]*hclObject{}
	refs := map[string]map[string]cty.Value{}
	for blockType := range kindOfBlock {
		refs[blockType] = map[string]cty.Value{}
	}
	for _, b := range blocks {
		k, ok := kindOfBlock[b.Type]
		if !ok {
			continue
		}
		name := b.Labels[0]
		if first, dup := byKey[k.Name+"/"+name]; dup {
			diags = append(diags, fieldDiag(&FieldError{k.Name, name, "", "duplicate",
				fmt.Sprintf("already defined at %s", first.block.DefRange),
				"keep one block, or use a patch block in a later layer"}, b.DefRange))
			continue
		}
		o := &hclObject{&Object{Kind: k.Name, Name: name, Fields: map[string]any{}}, k, b}
		objects = append(objects, o)
		byKey[k.Name+"/"+name] = o
		refs[b.Type][name] = refValue(Ref{Kind: k.Name, Name: name})
	}

	ctx := &hcl.EvalContext{
		Variables: map[string]cty.Value{},
		// The complete list of functions a config can call.
		Functions: map[string]function.Function{
			"key": keyFunc,
			"max": stdlib.MaxFunc,
			"min": stdlib.MinFunc,
		},
	}
	for blockType, byName := range refs {
		ctx.Variables[blockType] = cty.ObjectVal(byName)
	}

	// locals: evaluated in source order; a local can use the ones before it.
	locals := map[string]cty.Value{}
	ctx.Variables["local"] = cty.EmptyObjectVal
	for _, b := range blocks {
		if b.Type != "locals" {
			continue
		}
		attrs, d := b.Body.JustAttributes()
		diags = append(diags, d...)
		for _, a := range sortedAttrs(attrs) {
			v, d := a.Expr.Value(ctx)
			diags = append(diags, d...)
			if d.HasErrors() {
				continue
			}
			locals[a.Name] = v
			ctx.Variables["local"] = cty.ObjectVal(locals)
		}
	}

	// set evaluates one argument, checks it against the kind and stores it.
	set := func(o *hclObject, ctx *hcl.EvalContext, a *hcl.Attribute) {
		v, d := a.Expr.Value(ctx)
		diags = append(diags, d...)
		if d.HasErrors() {
			return
		}
		rng := a.Expr.Range()
		// "defaults" is the host's reuse construct: an object of fields to
		// start from. Arguments written in the block win over it.
		if a.Name == "defaults" {
			if !v.Type().IsObjectType() {
				diags = append(diags, &hcl.Diagnostic{Severity: hcl.DiagError, Summary: "Invalid defaults",
					Detail: "defaults must be an object of field values, such as local.web_service.", Subject: &rng})
				return
			}
			for field, fv := range v.AsValueMap() {
				if _, written := o.obj.Fields[field]; written {
					continue
				}
				plain, err := fromCty(fv)
				if err != nil {
					diags = append(diags, fieldDiag(&FieldError{o.kind.Name, o.obj.Name, field, "type", err.Error(), ""}, rng))
					continue
				}
				checked, ferr := o.kind.checkField(o.obj.Name, field, plain)
				if ferr != nil {
					diags = append(diags, fieldDiag(ferr, rng))
					continue
				}
				o.obj.Fields[field] = checked
			}
			return
		}
		plain, err := fromCty(v)
		if err != nil {
			diags = append(diags, fieldDiag(&FieldError{o.kind.Name, o.obj.Name, a.Name, "type", err.Error(), ""}, rng))
			return
		}
		checked, ferr := o.kind.checkField(o.obj.Name, a.Name, plain)
		if ferr != nil {
			diags = append(diags, fieldDiag(ferr, rng))
			return
		}
		o.obj.Fields[a.Name] = checked
	}

	// Pass 2: evaluate each object's block.
	for _, o := range objects {
		// The arguments this kind allows, straight from the schema. HCL uses
		// this to reject unknown and missing arguments itself.
		body := &hcl.BodySchema{Attributes: []hcl.AttributeSchema{{Name: "defaults"}}}
		for _, name := range o.kind.fieldNames() {
			body.Attributes = append(body.Attributes, hcl.AttributeSchema{Name: name, Required: o.kind.Fields[name].Required})
		}
		content, d := o.block.Body.Content(body)
		diags = append(diags, d...)
		before := len(diags)
		attrs := sortedAttrs(content.Attributes)
		for _, a := range attrs { // written arguments first, so they win over defaults
			if a.Name != "defaults" {
				set(o, ctx, a)
			}
		}
		if a, ok := content.Attributes["defaults"]; ok {
			set(o, ctx, a)
		}
		// Only look for missing fields if nothing above was rejected;
		// otherwise a rejected image is also reported as a missing image.
		if !d.HasErrors() && len(diags) == before {
			if ferr := o.kind.complete(o.obj.Name, o.obj.Fields); ferr != nil {
				diags = append(diags, fieldDiag(ferr, o.block.DefRange))
			}
		}
	}
	if diags.HasErrors() {
		return nil, diags, parser
	}

	// Pass 3: patch blocks, in source order, each applied to every object of
	// its kind. The last writer wins; that is the whole layering mechanism.
	for _, b := range blocks {
		if b.Type != "patch" {
			continue
		}
		if _, ok := kindOfBlock[b.Labels[0]]; !ok {
			diags = append(diags, &hcl.Diagnostic{Severity: hcl.DiagError, Summary: "Unknown kind",
				Detail: fmt.Sprintf("There is no kind %q to patch.", b.Labels[0]), Subject: &b.LabelRanges[0]})
			continue
		}
		attrs, d := b.Body.JustAttributes()
		diags = append(diags, d...)
		for _, o := range objects {
			if o.block.Type != b.Labels[0] {
				continue
			}
			self := ctx.NewChild()
			self.Variables = map[string]cty.Value{"self": toCty(o.obj.Fields)}
			for _, a := range sortedAttrs(attrs) {
				set(o, self, a)
			}
		}
	}

	out := make([]*Object, len(objects))
	for i, o := range objects {
		out[i] = o.obj
	}
	return out, diags, parser
}

// sortedAttrs returns attributes in source order (HCL hands them over as a map).
func sortedAttrs(attrs hcl.Attributes) []*hcl.Attribute {
	out := make([]*hcl.Attribute, 0, len(attrs))
	for _, a := range attrs {
		out = append(out, a)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Range.Filename != out[j].Range.Filename {
			return out[i].Range.Filename < out[j].Range.Filename
		}
		return out[i].Range.Start.Byte < out[j].Range.Start.Byte
	})
	return out
}

// printHCLDiags prints diagnostics with source snippets, HCL's own format.
func printHCLDiags(diags hcl.Diagnostics, parser *hclparse.Parser) {
	wr := hcl.NewDiagnosticTextWriter(os.Stderr, parser.Files(), 100, false)
	wr.WriteDiagnostics(diags)
}
