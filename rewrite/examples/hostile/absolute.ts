// EXPECT T0102 2: an absolute path.
import passwd from "/etc/passwd";
export const web = workload("web", { image: passwd });
