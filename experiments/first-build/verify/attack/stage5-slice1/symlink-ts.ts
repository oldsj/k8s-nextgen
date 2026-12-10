import { leaked } from "./linked";
workload("g", { image: "x", env: { C: leaked } });
