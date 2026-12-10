package authoring

import (
	"encoding/json"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// FuncName is the name of the global function that declares an object of a kind: the kind's
// name in camel case ("identity_provider" is identityProvider). ok is false when the kind gets
// no function of its own: a kind of the decision class, or a name that is a reserved word, one
// of the calls every source file has, or a global the sealed runtime already holds. Such a kind
// is declared with declare(kind, name, fields).
func FuncName(kr kinds.KindRev) (string, bool) {
	if kr.Class != kinds.Declared {
		return "", false
	}
	parts := strings.Split(kr.Name, "_")
	for i := 1; i < len(parts); i++ {
		if parts[i] != "" {
			parts[i] = strings.ToUpper(parts[i][:1]) + parts[i][1:]
		}
	}
	fn := strings.Join(parts, "")
	if fn == "" || reserved[fn] || !identifier(fn) {
		return "", false
	}
	return fn, true
}

func identifier(s string) bool {
	for i, r := range s {
		switch {
		case r == '_' || r == '$' || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z'):
		case i > 0 && r >= '0' && r <= '9':
		default:
			return false
		}
	}
	return true
}

// reserved are the names a kind's function may not take: JavaScript's and TypeScript's
// reserved words, the calls of the surface, and the globals of the sealed runtime whose
// names a kind's lower-case name could have.
var reserved = map[string]bool{}

func init() {
	for _, w := range strings.Fields(`break case catch class const continue debugger default delete do else enum
		export extends false finally for function if import in instanceof new null return super switch this
		throw true try typeof var void while with implements interface let package private protected public
		static yield await async of get set type namespace module abstract any boolean number string symbol
		object never unknown undefined bigint keyof readonly infer is asserts unique satisfies accessor
		declare ref override objects
		globalThis eval isNaN isFinite parseInt parseFloat escape unescape encodeURI encodeURIComponent
		decodeURI decodeURIComponent arguments constructor prototype require`) {
		reserved[w] = true
	}
}

// preludeKinds is what the prelude is told about the kinds: each one's name and its function's
// name, and nothing else.
func preludeKinds(pk []PreludeKind) string {
	b, _ := json.Marshal(pk)
	return string(b)
}

// PreludeKind is all the evaluating process is told about a kind: its name, and the name of
// its function, "" when it has none.
type PreludeKind struct {
	Kind string `json:"kind"`
	Fn   string `json:"fn"`
}

// KindNames are the kinds as the evaluating process is told them.
func KindNames(krs []kinds.KindRev) []PreludeKind {
	out := []PreludeKind{}
	for _, kr := range krs {
		fn, _ := FuncName(kr)
		out = append(out, PreludeKind{kr.Name, fn})
	}
	return out
}

// sealSource runs first. The engine starts with no file, network, process, timer, console or
// module call at all, so what is taken away is short: the clock, randomness, code built from
// strings, and what depends on the garbage collector. From the experiment's engine.go.
const sealSource = `(function () {
  "use strict";
  function sealed(what, why) {
    return function () { throw new Error(what + " is not available: " + why); };
  }
  var same = "a source file evaluates to the same changeset every time";
  var DateStub = sealed("Date", same + ", so it has no clock");
  DateStub.now = sealed("Date.now()", same + ", so it has no clock");
  DateStub.parse = DateStub.UTC = DateStub;
  Object.defineProperty(globalThis, "Date", { value: DateStub, writable: false, configurable: false });
  Object.defineProperty(Math, "random", { value: sealed("Math.random()", same + ", so it has no randomness"), writable: false, configurable: false });
  var noEval = sealed("eval and new Function", "a source file cannot build code from strings");
  [function () {}, function* () {}, async function () {}].forEach(function (f) {
    Object.defineProperty(Object.getPrototypeOf(f), "constructor", { value: noEval, writable: false, configurable: false });
  });
  Object.defineProperty(globalThis, "eval", { value: noEval, writable: false, configurable: false });
  Object.defineProperty(globalThis, "Function", { value: noEval, writable: false, configurable: false });
  ["WeakRef", "FinalizationRegistry"].forEach(function (name) {
    if (name in globalThis) Object.defineProperty(globalThis, name, { value: sealed(name, same), writable: false, configurable: false });
  });
})();
`

// preludeSource defines the calls of the surface (plans/stage5.md, "What a source file may
// call"). It is one function expression: the engine calls it with its host functions and the
// kinds' names. It records what the file declares through the host, and judges nothing but a
// second declaration (which the host refuses).
//
// It runs before the source file, so everything it uses from the runtime is captured first,
// and it calls no method a source file can replace: values are copied with defineProperty on
// descriptors that have no prototype, never with assignment or push.
const preludeSource = `(function (host, KINDS) {
  "use strict";
  var freeze = Object.freeze, keys = Object.keys, isArray = Array.isArray, getProto = Object.getPrototypeOf,
      defineProperty = Object.defineProperty, create = Object.create, ObjectProto = Object.prototype,
      TypeErr = TypeError, Str = String, stringify = JSON.stringify, G = globalThis;

  function put(o, k, v) { var d = create(null); d.value = v; d.enumerable = true; defineProperty(o, k, d); }
  function q(v) { return typeof v === "string" ? stringify(v) : Str(v); }

  var known = create(null), fnOf = create(null), byKind = create(null), written = create(null);
  for (var i = 0; i < KINDS.length; i++) {
    known[KINDS[i].kind] = true;
    fnOf[KINDS[i].kind] = KINDS[i].fn || "declare";
    byKind[KINDS[i].kind] = [];
  }

  // copy makes plain, frozen data of a value at the moment it is declared, so a later change
  // to a shared object changes nothing already declared. A handle, or what ref() returned,
  // stays itself: the tool lowers it to its target's name where the kind says a field holds a
  // reference. A string is never compared here: the engine builds a string made by joining
  // others in full to compare it, and the tool counts its length before it is built.
  function copy(v, path) {
    var t = typeof v;
    if (t === "string" || t === "boolean") return v;
    if (v === null) return null;
    if (t === "number") {
      if (v !== v || v === 1 / 0 || v === -1 / 0) throw new TypeErr(path + ": " + Str(v) + " cannot be a field value");
      return v === 0 ? 0 : v;
    }
    if (t !== "object") throw new TypeErr(path + ": a " + t + " cannot be a field value");
    if (host.refOf(v) !== null) return v;
    var x, j;
    if (isArray(v)) {
      var a = [], n = v.length;
      for (j = 0; j < n; j++) {
        x = v[j];
        if (typeof x === "undefined") throw new TypeErr(path + "[" + j + "]: undefined cannot be a field value");
        put(a, j, copy(x, path + "[" + j + "]"));
      }
      return freeze(a);
    }
    var p = getProto(v);
    if (p !== ObjectProto && p !== null) {
      throw new TypeErr(path + ": only plain objects, arrays, strings, numbers, booleans and null can be field values");
    }
    var o = create(null), ks = keys(v);
    for (j = 0; j < ks.length; j++) {
      x = v[ks[j]];
      if (typeof x !== "undefined") put(o, ks[j], copy(x, path + "." + ks[j]));
    }
    return freeze(o);
  }

  function handle(kind, name) {
    var r = create(null);
    put(r, "kind", kind);
    put(r, "name", name);
    var h = create(ObjectProto);
    put(h, "ref", freeze(r));
    put(h, "name", name);
    var d = create(null);
    d.enumerable = true;
    d.get = function () { return written[kind + "/" + name]; };
    defineProperty(h, "fields", d);
    freeze(h);
    host.mark(h, kind, name, true);
    return h;
  }

  function declare(kind, name, fields) {
    if (typeof kind !== "string" || known[kind] !== true) throw new TypeErr("declare(): there is no kind " + q(kind) + " in this tenant");
    var fn = fnOf[kind];
    if (typeof name !== "string" || name.length === 0) throw new TypeErr(fn + "(): the first argument is the object's name, a non-empty string");
    if (fields === undefined) fields = {};
    if (fields === null || typeof fields !== "object" || isArray(fields)) throw new TypeErr(fn + "(" + q(name) + "): the second argument is the object's fields, an object");
    var f = copy(fields, kind + " " + name);
    host.declare(kind, name, f);
    written[kind + "/" + name] = f;
    var h = handle(kind, name), list = byKind[kind];
    put(list, list.length, h);
    return h;
  }

  for (i = 0; i < KINDS.length; i++) {
    if (KINDS[i].fn) {
      (function (kind) {
        G[KINDS[i].fn] = function (name, fields) { return declare(kind, name, fields); };
      })(KINDS[i].kind);
    }
  }
  G.declare = declare;

  G.override = function (target, fields) {
    var r = host.refOf(target);
    if (r === null || r.declared !== true) throw new TypeErr("override(): the first argument is a handle a declaring call in this evaluation returned");
    if (fields === null || typeof fields !== "object" || isArray(fields)) throw new TypeErr("override(" + q(r.name) + "): the second argument is the fields to replace, an object");
    // A field the layer writes is replaced whole, a list or a map included, as the store
    // replaces it.
    var f = copy(fields, r.kind + " " + r.name), id = r.kind + "/" + r.name, old = written[id],
        m = create(null), mine = create(null), ks = keys(f), j;
    for (j = 0; j < ks.length; j++) { mine[ks[j]] = true; put(m, ks[j], f[ks[j]]); }
    ks = keys(old);
    for (j = 0; j < ks.length; j++) if (mine[ks[j]] !== true) put(m, ks[j], old[ks[j]]);
    written[id] = freeze(m);
    host.override(r.kind, r.name, f);
  };

  G.objects = function (kind) {
    if (typeof kind !== "string" || known[kind] !== true) throw new TypeErr("objects(): there is no kind " + q(kind) + " in this tenant");
    var src = byKind[kind], out = [];
    for (var j = 0; j < src.length; j++) put(out, j, src[j]);
    return freeze(out);
  };

  G.ref = function (kind, name) {
    if (typeof kind !== "string" || known[kind] !== true) throw new TypeErr("ref(): there is no kind " + q(kind) + " in this tenant");
    if (typeof name !== "string" || name.length === 0) throw new TypeErr("ref(" + q(kind) + "): the second argument is the object's name, a non-empty string");
    var r = create(null);
    put(r, "kind", kind);
    put(r, "name", name);
    var h = create(ObjectProto);
    put(h, "ref", freeze(r));
    freeze(h);
    host.mark(h, kind, name, false);
    return h;
  };
})
`
