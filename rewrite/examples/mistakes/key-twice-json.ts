// The mistake is in the file it imports: one key written twice.
import fields from "./twice.json";
export const web = workload("web", fields);
