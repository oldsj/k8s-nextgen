// EXPECT server 4: the control plane refuses the field, and the place is the override's.
import { api } from "./base";

override(api, { memroy: "512Mi" });
