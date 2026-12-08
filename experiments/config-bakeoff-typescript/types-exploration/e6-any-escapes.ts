// One "as any" switches the type checker off for the whole object.
export const a = workload("a", { imge: "registry.example/a:latest", replicas: "many" } as any);
