// A kind whose name is not an identifier, through declare() and override().
const h = declare("demo-widget", "a", { shape: "s" });
override(h, { shape: "t" });
