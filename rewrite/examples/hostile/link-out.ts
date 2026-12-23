// EXPECT T0102 3: a symbolic link that leaves the folder. scripts/cli.sh makes the link `outside`.
export const web = workload("web", { image });
import { image } from "./outside/image";
