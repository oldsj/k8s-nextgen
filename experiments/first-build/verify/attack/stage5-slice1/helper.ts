// A helper declares; the caller's line is where the person wrote the object.
function svc(name: string, port: number) {
  return workload(name, { image: "x", ports: [{ port }] });
}
svc("one", 80);
svc("two", 99999);
