package main

// Construction G: a restricted grammar, parsed by hand into an AST of allowed
// nodes only, resolved against the scope's logical tables, and printed as
// server-written SQL. Every literal is a bound parameter, every identifier is
// one the server knows, quoted; nothing from the input is copied verbatim.

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// errSubset is the one message for anything outside the subset.
var errSubset = errors.New("query not in the supported subset")

const gMaxDepth = 32     // parser recursion
const gMaxExprDepth = 10 // emitted expression tree, matches SQLITE_LIMIT_EXPR_DEPTH
const gMaxLike = 64

var gFunctions = map[string]bool{"count": true, "min": true, "max": true, "sum": true, "coalesce": true, "lower": true, "upper": true, "length": true}

var gKeywords = map[string]bool{}

func init() {
	for _, k := range strings.Fields("SELECT DISTINCT FROM AS JOIN LEFT INNER ON WHERE GROUP BY ORDER ASC DESC LIMIT AND OR NOT IN IS NULL BETWEEN LIKE TRUE FALSE") {
		gKeywords[k] = true
	}
}

type tokKind int

const (
	tIdent tokKind = iota
	tKeyword
	tString
	tNumber
	tPunct
	tEOF
)

type token struct {
	k tokKind
	s string // keyword upper-cased; ident lower-cased
}

func gLex(src string) ([]token, error) {
	var out []token
	for i := 0; i < len(src); {
		c := src[i]
		switch {
		case c == ' ' || c == '\t' || c == '\n' || c == '\r':
			i++
		case c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '_':
			j := i
			for j < len(src) && (src[j] >= 'a' && src[j] <= 'z' || src[j] >= 'A' && src[j] <= 'Z' || src[j] == '_' || src[j] >= '0' && src[j] <= '9') {
				j++
			}
			w := src[i:j]
			if gKeywords[strings.ToUpper(w)] {
				out = append(out, token{tKeyword, strings.ToUpper(w)})
			} else {
				out = append(out, token{tIdent, strings.ToLower(w)})
			}
			i = j
		case c >= '0' && c <= '9':
			j := i
			dot := false
			for j < len(src) && (src[j] >= '0' && src[j] <= '9' || src[j] == '.' && !dot) {
				if src[j] == '.' {
					dot = true
				}
				j++
			}
			if j-i > 20 {
				return nil, errSubset
			}
			out = append(out, token{tNumber, src[i:j]})
			i = j
		case c == '\'':
			var b strings.Builder
			j := i + 1
			for {
				if j >= len(src) {
					return nil, errSubset
				}
				if src[j] == '\'' {
					if j+1 < len(src) && src[j+1] == '\'' {
						b.WriteByte('\'')
						j += 2
						continue
					}
					break
				}
				b.WriteByte(src[j])
				j++
			}
			if b.Len() > 1024 {
				return nil, errSubset
			}
			out = append(out, token{tString, b.String()})
			i = j + 1
		default:
			two := ""
			if i+1 < len(src) {
				two = src[i : i+2]
			}
			switch two {
			case "!=", "<>", "<=", ">=":
				out = append(out, token{tPunct, two})
				i += 2
				continue
			}
			switch c {
			case '(', ')', ',', '.', '*', '=', '<', '>', '-':
				out = append(out, token{tPunct, string(c)})
				i++
			default:
				return nil, errSubset
			}
		}
		if len(out) > 2000 {
			return nil, errSubset
		}
	}
	return append(out, token{k: tEOF}), nil
}

// AST

type gExpr interface{}
type gCol struct{ qual, name string }
type gLit struct{ v any }
type gNot struct{ x gExpr }
type gBin struct {
	op   string
	l, r gExpr
}
type gIsNull struct {
	x   gExpr
	not bool
}
type gIn struct {
	x     gExpr
	not   bool
	items []gLit
}
type gBetween struct {
	x      gExpr
	not    bool
	lo, hi gExpr
}
type gLike struct {
	x   gExpr
	not bool
	pat string
}
type gCall struct {
	name string
	star bool
	args []gExpr
}

type gItem struct {
	e     gExpr
	alias string
}
type gTable struct{ name, alias string }
type gJoin struct {
	left bool
	t    gTable
	on   gExpr
}
type gOrder struct {
	e    gExpr
	desc bool
}
type gSelect struct {
	distinct bool
	star     bool
	items    []gItem
	from     gTable
	joins    []gJoin
	where    gExpr
	group    []gExpr
	order    []gOrder
	limit    *int64
}

type gParser struct {
	t     []token
	p     int
	depth int
}

func (p *gParser) peek() token { return p.t[p.p] }
func (p *gParser) next() token { t := p.t[p.p]; p.p++; return t }
func (p *gParser) kw(s string) bool {
	if t := p.peek(); t.k == tKeyword && t.s == s {
		p.p++
		return true
	}
	return false
}
func (p *gParser) punct(s string) bool {
	if t := p.peek(); t.k == tPunct && t.s == s {
		p.p++
		return true
	}
	return false
}
func (p *gParser) ident() (string, error) {
	if t := p.peek(); t.k == tIdent {
		p.p++
		return t.s, nil
	}
	return "", errSubset
}

func gParse(src string) (*gSelect, error) {
	toks, err := gLex(src)
	if err != nil {
		return nil, err
	}
	p := &gParser{t: toks}
	s := &gSelect{}
	if !p.kw("SELECT") {
		return nil, errSubset
	}
	s.distinct = p.kw("DISTINCT")
	if p.punct("*") {
		s.star = true
	} else {
		for {
			e, err := p.expr()
			if err != nil {
				return nil, err
			}
			it := gItem{e: e}
			if p.kw("AS") {
				if it.alias, err = p.ident(); err != nil {
					return nil, err
				}
			}
			s.items = append(s.items, it)
			if !p.punct(",") {
				break
			}
		}
	}
	if !p.kw("FROM") {
		return nil, errSubset
	}
	if s.from, err = p.table(); err != nil {
		return nil, err
	}
	for {
		j := gJoin{}
		if p.kw("LEFT") {
			j.left = true
			if !p.kw("JOIN") {
				return nil, errSubset
			}
		} else if p.kw("INNER") {
			if !p.kw("JOIN") {
				return nil, errSubset
			}
		} else if !p.kw("JOIN") {
			break
		}
		if j.t, err = p.table(); err != nil {
			return nil, err
		}
		if !p.kw("ON") {
			return nil, errSubset
		}
		if j.on, err = p.expr(); err != nil {
			return nil, err
		}
		s.joins = append(s.joins, j)
	}
	if p.kw("WHERE") {
		if s.where, err = p.expr(); err != nil {
			return nil, err
		}
	}
	if p.kw("GROUP") {
		if !p.kw("BY") {
			return nil, errSubset
		}
		for {
			c, err := p.colref()
			if err != nil {
				return nil, err
			}
			s.group = append(s.group, c)
			if !p.punct(",") {
				break
			}
		}
	}
	if p.kw("ORDER") {
		if !p.kw("BY") {
			return nil, errSubset
		}
		for {
			c, err := p.colref()
			if err != nil {
				return nil, err
			}
			o := gOrder{e: c}
			if p.kw("DESC") {
				o.desc = true
			} else {
				p.kw("ASC")
			}
			s.order = append(s.order, o)
			if !p.punct(",") {
				break
			}
		}
	}
	if p.kw("LIMIT") {
		t := p.next()
		if t.k != tNumber {
			return nil, errSubset
		}
		n, err := strconv.ParseInt(t.s, 10, 64)
		if err != nil || n < 0 {
			return nil, errSubset
		}
		s.limit = &n
	}
	if p.peek().k != tEOF {
		return nil, errSubset
	}
	return s, nil
}

func (p *gParser) table() (gTable, error) {
	n, err := p.ident()
	if err != nil {
		return gTable{}, err
	}
	t := gTable{name: n, alias: n}
	if p.kw("AS") {
		if t.alias, err = p.ident(); err != nil {
			return t, err
		}
	} else if p.peek().k == tIdent {
		t.alias, _ = p.ident()
	}
	return t, nil
}

func (p *gParser) colref() (gExpr, error) {
	a, err := p.ident()
	if err != nil {
		return nil, err
	}
	if p.punct(".") {
		b, err := p.ident()
		if err != nil {
			return nil, err
		}
		return gCol{a, b}, nil
	}
	return gCol{"", a}, nil
}

func (p *gParser) enter() error {
	p.depth++
	if p.depth > gMaxDepth {
		return errSubset
	}
	return nil
}

func (p *gParser) expr() (gExpr, error) {
	if err := p.enter(); err != nil {
		return nil, err
	}
	defer func() { p.depth-- }()
	l, err := p.and()
	if err != nil {
		return nil, err
	}
	for p.kw("OR") {
		r, err := p.and()
		if err != nil {
			return nil, err
		}
		l = gBin{"OR", l, r}
	}
	return l, nil
}

func (p *gParser) and() (gExpr, error) {
	l, err := p.not()
	if err != nil {
		return nil, err
	}
	for p.kw("AND") {
		r, err := p.not()
		if err != nil {
			return nil, err
		}
		l = gBin{"AND", l, r}
	}
	return l, nil
}

func (p *gParser) not() (gExpr, error) {
	if p.kw("NOT") {
		if err := p.enter(); err != nil {
			return nil, err
		}
		defer func() { p.depth-- }()
		x, err := p.not()
		if err != nil {
			return nil, err
		}
		return gNot{x}, nil
	}
	return p.cmp()
}

func (p *gParser) cmp() (gExpr, error) {
	l, err := p.primary()
	if err != nil {
		return nil, err
	}
	if t := p.peek(); t.k == tPunct {
		switch t.s {
		case "=", "!=", "<>", "<", "<=", ">", ">=":
			p.p++
			r, err := p.primary()
			if err != nil {
				return nil, err
			}
			op := t.s
			if op == "<>" {
				op = "!="
			}
			return gBin{op, l, r}, nil
		}
	}
	if p.kw("IS") {
		not := p.kw("NOT")
		if !p.kw("NULL") {
			return nil, errSubset
		}
		return gIsNull{l, not}, nil
	}
	not := p.kw("NOT")
	switch {
	case p.kw("IN"):
		if !p.punct("(") {
			return nil, errSubset
		}
		in := gIn{x: l, not: not}
		for {
			e, err := p.literal()
			if err != nil {
				return nil, err
			}
			in.items = append(in.items, e)
			if len(in.items) > 50 {
				return nil, errSubset
			}
			if !p.punct(",") {
				break
			}
		}
		if !p.punct(")") {
			return nil, errSubset
		}
		return in, nil
	case p.kw("BETWEEN"):
		lo, err := p.primary()
		if err != nil {
			return nil, err
		}
		if !p.kw("AND") {
			return nil, errSubset
		}
		hi, err := p.primary()
		if err != nil {
			return nil, err
		}
		return gBetween{l, not, lo, hi}, nil
	case p.kw("LIKE"):
		t := p.next()
		if t.k != tString || len(t.s) > gMaxLike {
			return nil, errSubset
		}
		return gLike{l, not, t.s}, nil
	}
	if not {
		return nil, errSubset
	}
	return l, nil
}

func (p *gParser) literal() (gLit, error) {
	neg := p.punct("-")
	t := p.next()
	switch {
	case t.k == tNumber:
		if strings.Contains(t.s, ".") {
			f, err := strconv.ParseFloat(t.s, 64)
			if err != nil {
				return gLit{}, errSubset
			}
			if neg {
				f = -f
			}
			return gLit{f}, nil
		}
		n, err := strconv.ParseInt(t.s, 10, 64)
		if err != nil {
			return gLit{}, errSubset
		}
		if neg {
			n = -n
		}
		return gLit{n}, nil
	case neg:
		return gLit{}, errSubset
	case t.k == tString:
		return gLit{t.s}, nil
	case t.k == tKeyword && t.s == "NULL":
		return gLit{nil}, nil
	case t.k == tKeyword && t.s == "TRUE":
		return gLit{int64(1)}, nil
	case t.k == tKeyword && t.s == "FALSE":
		return gLit{int64(0)}, nil
	}
	return gLit{}, errSubset
}

func (p *gParser) primary() (gExpr, error) {
	t := p.peek()
	switch {
	case t.k == tPunct && t.s == "(":
		p.p++
		e, err := p.expr()
		if err != nil {
			return nil, err
		}
		if !p.punct(")") {
			return nil, errSubset
		}
		return e, nil
	case t.k == tIdent:
		if p.t[p.p+1].k == tPunct && p.t[p.p+1].s == "(" {
			p.p += 2
			if !gFunctions[t.s] {
				return nil, errSubset
			}
			c := gCall{name: t.s}
			if p.punct("*") {
				if t.s != "count" {
					return nil, errSubset
				}
				c.star = true
			} else {
				for {
					if err := p.enter(); err != nil {
						return nil, err
					}
					e, err := p.expr()
					p.depth--
					if err != nil {
						return nil, err
					}
					c.args = append(c.args, e)
					if len(c.args) > 8 {
						return nil, errSubset
					}
					if !p.punct(",") {
						break
					}
				}
			}
			if !p.punct(")") {
				return nil, errSubset
			}
			return c, nil
		}
		return p.colref()
	default:
		return p.literal()
	}
}

// Compiler

type gCompiled struct {
	sql    string
	args   []any
	header []string
}

type gScope struct {
	tables  map[string][]string // logical table -> columns
	from    []gTable            // in FROM order
	aliasNo map[string]int
	args    []any
	selAl   map[string]int
}

func gCompile(sel *gSelect, s *scope) (*gCompiled, error) {
	tables := s.tables()
	gs := &gScope{tables: tables, aliasNo: map[string]int{}, selAl: map[string]int{}}
	all := append([]gTable{sel.from}, func() []gTable {
		var t []gTable
		for _, j := range sel.joins {
			t = append(t, j.t)
		}
		return t
	}()...)
	for i, t := range all {
		if _, ok := tables[t.name]; !ok {
			return nil, fmt.Errorf("no such table: %s", t.name)
		}
		if _, dup := gs.aliasNo[t.alias]; dup {
			return nil, errSubset
		}
		gs.aliasNo[t.alias] = i
		gs.from = append(gs.from, t)
	}
	out := &gCompiled{}
	var b strings.Builder
	b.WriteString("SELECT ")
	if sel.distinct {
		b.WriteString("DISTINCT ")
	}
	if sel.star {
		if len(all) > 1 {
			return nil, errSubset
		}
		for i, c := range tables[all[0].name] {
			if i > 0 {
				b.WriteString(", ")
			}
			fmt.Fprintf(&b, `"t0".%s AS "c%d"`, qi(c), i)
			out.header = append(out.header, c)
		}
	} else {
		for i, it := range sel.items {
			if i > 0 {
				b.WriteString(", ")
			}
			e, err := gs.emit(it.e, 1)
			if err != nil {
				return nil, err
			}
			fmt.Fprintf(&b, `%s AS "c%d"`, e, i)
			h := it.alias
			if h == "" {
				if c, ok := it.e.(gCol); ok {
					h = c.name
				} else {
					h = fmt.Sprintf("c%d", i)
				}
			}
			if it.alias != "" {
				gs.selAl[it.alias] = i
			}
			out.header = append(out.header, h)
		}
	}
	fmt.Fprintf(&b, " FROM temp.%s AS \"t0\"", qi(all[0].name))
	for i, j := range sel.joins {
		if j.left {
			b.WriteString(" LEFT")
		}
		on, err := gs.emit(j.on, 1)
		if err != nil {
			return nil, err
		}
		fmt.Fprintf(&b, " JOIN temp.%s AS \"t%d\" ON %s", qi(j.t.name), i+1, on)
	}
	if sel.where != nil {
		w, err := gs.emit(sel.where, 1)
		if err != nil {
			return nil, err
		}
		b.WriteString(" WHERE " + w)
	}
	if len(sel.group) > 0 {
		b.WriteString(" GROUP BY ")
		for i, g := range sel.group {
			if i > 0 {
				b.WriteString(", ")
			}
			e, err := gs.emit(g, 1)
			if err != nil {
				return nil, err
			}
			b.WriteString(e)
		}
	}
	if len(sel.order) > 0 {
		b.WriteString(" ORDER BY ")
		for i, o := range sel.order {
			if i > 0 {
				b.WriteString(", ")
			}
			var e string
			if c, ok := o.e.(gCol); ok && c.qual == "" {
				if n, ok := gs.selAl[c.name]; ok {
					e = fmt.Sprintf(`"c%d"`, n)
				}
			}
			if e == "" {
				var err error
				if e, err = gs.emit(o.e, 1); err != nil {
					return nil, err
				}
			}
			b.WriteString(e)
			if o.desc {
				b.WriteString(" DESC")
			}
		}
	}
	if sel.limit != nil {
		b.WriteString(" LIMIT ?")
		gs.args = append(gs.args, *sel.limit)
	}
	out.sql, out.args = b.String(), gs.args
	return out, nil
}

func (gs *gScope) param(v any) string {
	gs.args = append(gs.args, v)
	return "?"
}

func (gs *gScope) emit(e gExpr, d int) (string, error) {
	if d > gMaxExprDepth {
		return "", errSubset
	}
	switch x := e.(type) {
	case gCol:
		if x.qual != "" {
			i, ok := gs.aliasNo[x.qual]
			if !ok {
				return "", fmt.Errorf("no such column: %s.%s", x.qual, x.name)
			}
			if !contains(gs.tables[gs.from[i].name], x.name) {
				return "", fmt.Errorf("no such column: %s.%s", x.qual, x.name)
			}
			return fmt.Sprintf(`"t%d".%s`, i, qi(x.name)), nil
		}
		found := -1
		for i, t := range gs.from {
			if contains(gs.tables[t.name], x.name) {
				if found >= 0 {
					return "", fmt.Errorf("ambiguous column name: %s", x.name)
				}
				found = i
			}
		}
		if found < 0 {
			return "", fmt.Errorf("no such column: %s", x.name)
		}
		return fmt.Sprintf(`"t%d".%s`, found, qi(x.name)), nil
	case gLit:
		if x.v == nil {
			return "NULL", nil
		}
		return gs.param(x.v), nil
	case gNot:
		s, err := gs.emit(x.x, d+1)
		return "(NOT " + s + ")", err
	case gBin:
		if x.op == "AND" || x.op == "OR" {
			// Emit a chain of one operator as a balanced tree, so that
			// a AND b AND c ... stays within SQLite's expression depth.
			var terms []gExpr
			var flat func(gExpr)
			flat = func(e gExpr) {
				if b, ok := e.(gBin); ok && b.op == x.op {
					flat(b.l)
					flat(b.r)
					return
				}
				terms = append(terms, e)
			}
			flat(x)
			return gs.balanced(x.op, terms, d)
		}
		l, err := gs.emit(x.l, d+1)
		if err != nil {
			return "", err
		}
		r, err := gs.emit(x.r, d+1)
		if err != nil {
			return "", err
		}
		return "(" + l + " " + x.op + " " + r + ")", nil
	case gIsNull:
		s, err := gs.emit(x.x, d+1)
		if x.not {
			return "(" + s + " IS NOT NULL)", err
		}
		return "(" + s + " IS NULL)", err
	case gIn:
		s, err := gs.emit(x.x, d+1)
		if err != nil {
			return "", err
		}
		var ps []string
		for _, it := range x.items {
			p, _ := gs.emit(it, d+1)
			ps = append(ps, p)
		}
		op := " IN "
		if x.not {
			op = " NOT IN "
		}
		return "(" + s + op + "(" + strings.Join(ps, ", ") + "))", nil
	case gBetween:
		s, err := gs.emit(x.x, d+1)
		if err != nil {
			return "", err
		}
		lo, err := gs.emit(x.lo, d+1)
		if err != nil {
			return "", err
		}
		hi, err := gs.emit(x.hi, d+1)
		if err != nil {
			return "", err
		}
		op := " BETWEEN "
		if x.not {
			op = " NOT BETWEEN "
		}
		return "(" + s + op + lo + " AND " + hi + ")", nil
	case gLike:
		s, err := gs.emit(x.x, d+1)
		op := " LIKE "
		if x.not {
			op = " NOT LIKE "
		}
		return "(" + s + op + gs.param(x.pat) + ")", err
	case gCall:
		if x.star {
			return "count(*)", nil
		}
		var as []string
		for _, a := range x.args {
			s, err := gs.emit(a, d+1)
			if err != nil {
				return "", err
			}
			as = append(as, s)
		}
		return x.name + "(" + strings.Join(as, ", ") + ")", nil
	}
	return "", errSubset
}

func contains(xs []string, s string) bool {
	for _, x := range xs {
		if x == s {
			return true
		}
	}
	return false
}

func (gs *gScope) balanced(op string, terms []gExpr, d int) (string, error) {
	if len(terms) == 1 {
		return gs.emit(terms[0], d)
	}
	if d > gMaxExprDepth {
		return "", errSubset
	}
	m := len(terms) / 2
	l, err := gs.balanced(op, terms[:m], d+1)
	if err != nil {
		return "", err
	}
	r, err := gs.balanced(op, terms[m:], d+1)
	if err != nil {
		return "", err
	}
	return "(" + l + " " + op + " " + r + ")", nil
}
