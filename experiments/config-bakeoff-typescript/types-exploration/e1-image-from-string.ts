// The image type is `${string}@sha256:${string}`. What happens when the image
// is not a literal?
const digest = "9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b";

// (a) A template written in place: accepted, the checker sees "@sha256:" in it.
export const a = workload("a", { image: `registry.example/a@sha256:${digest}` });

// (b) The same template stored in a const first: its type is widened to string.
const image = `registry.example/b@sha256:${digest}`;
export const b = workload("b", { image });

// (c) A helper that takes the image as a plain string, the natural way to write it.
function service(name: string, image: string) {
  return workload(name, { image });
}
export const c = service("c", `registry.example/c@sha256:${digest}`);

// (d) Concatenation with +.
export const d = workload("d", { image: "registry.example/d@sha256:" + digest });
