// What a source file is given beside the language: a function for each kind, declare, override,
// objects and ref. It runs first. It takes away what would make two runs of one file differ,
// then keeps what the file declares, and returns the function that gives all of it as JSON.
//
// It judges one thing, a second declaration, and counts what a changeset holds. What it needs
// from the language it takes before the file runs, so a file that changes a built-in harms only
// itself.
(function (kindsJson, maxObjects, maxBytes) {
  "use strict";
  const G = globalThis, Err = Error, TypeErr = TypeError, Str = String;
  const { freeze, keys, create, defineProperty, getPrototypeOf, getOwnPropertyDescriptor } = Object;
  const ObjectProto = Object.prototype, isArray = Array.isArray, stringify = JSON.stringify, parse = JSON.parse;
  const wellFormed = Function.prototype.call.bind(Str.prototype.isWellFormed);

  // ---- What is taken away. ----
  function seal(o, name, value) { defineProperty(o, name, { value, writable: false, configurable: false }); }
  function sealed(what, why) { return function () { throw new Err(what + " is not available: " + why); }; }
  const same = "a source file gives the same changeset each time";
  const date = sealed("Date", same + ", so it has no clock");
  for (const f of ["now", "parse", "UTC"]) seal(date, f, date);
  seal(G, "Date", date);
  seal(Math, "random", sealed("Math.random()", same + ", so it has no randomness"));
  // Their last digit is the C library's, and differs between machines.
  for (const f of ["acos", "acosh", "asin", "asinh", "atan", "atan2", "atanh", "cbrt", "cos", "cosh", "exp", "expm1", "hypot",
    "log", "log10", "log1p", "log2", "sin", "sinh", "tan", "tanh"]) {
    seal(Math, f, sealed("Math." + f + "()", same + ", and its last digit differs between machines"));
  }
  const noEval = sealed("making code from a string", "a source file says what it declares in its own text");
  for (const f of [function () {}, function* () {}, async function () {}, async function* () {}]) {
    seal(getPrototypeOf(f), "constructor", noEval);
  }
  seal(G, "eval", noEval);
  seal(G, "Function", noEval);
  seal(G, "queueMicrotask", sealed("queueMicrotask()", "a source file waits for nothing"));
  // The places in every refusal are read from an error's stack.
  Err.stackTraceLimit = 64;
  Err.prepareStackTrace = undefined;
  for (const f of ["stackTraceLimit", "prepareStackTrace"]) {
    const value = Err[f];
    defineProperty(Err, f, { get() { return value; }, set: undefined, configurable: false });
  }

  // ---- What is declared. ----
  const REF = Symbol("ref");
  const known = create(null), callOf = create(null), byKind = create(null), byId = create(null);
  const declared = [], refused = [];
  let bytes = 0;

  function put(o, k, value) {
    const d = create(null);
    d.value = value;
    d.enumerable = d.writable = d.configurable = true;
    defineProperty(o, k, d);
  }
  function add(list, value) { put(list, list.length, value); }
  function q(v) { return typeof v === "string" ? stringify(v) : typeof v === "symbol" ? "a symbol" : Str(v); }
  function refOf(v) { return v !== null && typeof v === "object" ? getOwnPropertyDescriptor(v, REF)?.value : undefined; }
  function refuse(code, message, first) {
    add(refused, { code, message, stack: new Err().stack, first });
    throw new Err(message);
  }
  function spend(n) {
    bytes += n;
    if (bytes > maxBytes) refuse("T0204", "it declares more than " + maxBytes / 1048576 + " MiB, which is what a changeset holds");
  }
  function text(v, path) {
    spend(v.length);
    if (!wellFormed(v)) throw new TypeErr(path + ": the text holds half of a character");
    return v;
  }

  // Plain, frozen data as it is now, so that changing a shared object later changes nothing
  // already declared; and beside it the same as JSON says it, where a reference is
  // {"r": [kind, name, whether this file declares it]} and any other object {"o": {...}}.
  function copy(v, path, depth) {
    const t = typeof v;
    if (t === "string") return [text(v, path), v];
    if (t === "boolean" || v === null) return [v, v];
    if (t === "number") {
      if (v !== v || v === 1 / 0 || v === -1 / 0) throw new TypeErr(path + ": " + Str(v) + " cannot be a field's value");
      spend(8);
      return [v === 0 ? 0 : v, v === 0 ? 0 : v];
    }
    if (t !== "object") throw new TypeErr(path + ": a " + t + " cannot be a field's value");
    const r = refOf(v);
    if (r !== undefined) return [v, { __proto__: null, r }];
    if (depth === 0) throw new TypeErr(path + ": the value holds itself, or is nested too deep");
    if (isArray(v)) {
      const plain = [], out = [], n = v.length;
      for (let i = 0; i < n; i++) {
        const [a, b] = copy(v[i], path + "[" + i + "]", depth - 1);
        add(plain, a);
        add(out, b);
      }
      return [freeze(plain), out];
    }
    const proto = getPrototypeOf(v);
    if (proto !== ObjectProto && proto !== null) {
      throw new TypeErr(path + ": a field's value is text, a number, true, false, null, a list or a plain object");
    }
    const plain = create(null), o = create(null), names = keys(v);
    for (let i = 0; i < names.length; i++) {
      const k = names[i], x = v[k];
      if (x === undefined) continue;
      const [a, b] = copy(x, path + "." + text(k, path), depth - 1);
      put(plain, k, a);
      put(o, k, b);
    }
    return [freeze(plain), { __proto__: null, o }];
  }

  function handle(kind, name, own) {
    const h = create(ObjectProto);
    put(h, "ref", freeze({ __proto__: null, kind, name }));
    defineProperty(h, REF, { __proto__: null, value: freeze([kind, name, own]) });
    if (own) {
      put(h, "name", name);
      defineProperty(h, "fields", { __proto__: null, enumerable: true, get() { return byId[kind + "/" + name].plain; } });
    }
    return freeze(h);
  }
  function kindOf(call, kind) {
    if (typeof kind !== "string" || known[kind] !== true) throw new TypeErr(call + ": there is no kind " + q(kind) + " in this tenant");
  }
  function nameOf(call, name) {
    if (typeof name !== "string" || name === "") throw new TypeErr(call + ": an object's name is text, and not empty");
  }
  function fieldsOf(call, fields) {
    if (fields === null || typeof fields !== "object" || isArray(fields)) throw new TypeErr(call + ": an object's fields are written { field: value }");
  }

  function declare(kind, name, fields) {
    kindOf("declare()", kind);
    nameOf(callOf[kind] + "()", name);
    const call = callOf[kind] + "(" + q(name) + ")";
    if (fields === undefined) fields = {};
    fieldsOf(call, fields);
    const id = kind + "/" + text(name, call);
    if (byId[id] !== undefined) refuse("T0104", kind + " " + name + " is declared twice", byId[id].stack);
    if (declared.length >= maxObjects) refuse("T0204", "it declares more than " + maxObjects + " objects, which is what a changeset holds");
    const [plain, out] = copy(fields, kind + " " + name, 50);
    const object = { __proto__: null, kind, name, plain, fields: out.o, stack: new Err().stack, over: create(null) };
    byId[id] = object;
    add(declared, object);
    const h = handle(kind, name, true);
    add(byKind[kind], h);
    return h;
  }

  for (const [kind, call] of parse(kindsJson)) {
    known[kind] = true;
    callOf[kind] = call ?? "declare";
    byKind[kind] = [];
    if (call !== null) G[call] = function (name, fields) { return declare(kind, name, fields); };
  }
  G.declare = declare;
  G.override = function (target, fields) {
    const r = refOf(target);
    if (r === undefined || r[2] !== true) throw new TypeErr("override(): its first argument is the handle of an object this file declares");
    const call = "override(" + q(r[1]) + ")";
    fieldsOf(call, fields);
    // A field is replaced whole, a list or a map included, as the store replaces it.
    const [mine, out] = copy(fields, r[0] + " " + r[1], 50);
    const object = byId[r[0] + "/" + r[1]], stack = new Err().stack, plain = create(null);
    for (const k of keys(object.plain)) if (getOwnPropertyDescriptor(mine, k) === undefined) put(plain, k, object.plain[k]);
    for (const k of keys(mine)) {
      put(plain, k, mine[k]);
      put(object.fields, k, out.o[k]);
      put(object.over, k, stack);
    }
    object.plain = freeze(plain);
  };
  G.objects = function (kind) {
    kindOf("objects()", kind);
    const out = [], list = byKind[kind];
    for (let i = 0; i < list.length; i++) add(out, list[i]);
    return freeze(out);
  };
  G.ref = function (kind, name) {
    kindOf("ref()", kind);
    nameOf("ref(" + q(kind) + ")", name);
    return handle(kind, text(name, "ref()"), false);
  };

  return function () {
    const objects = [];
    for (let i = 0; i < declared.length; i++) {
      const { kind, name, fields, stack, over } = declared[i];
      add(objects, { __proto__: null, kind, name, fields, stack, over });
    }
    return stringify({ __proto__: null, objects, refused });
  };
})
