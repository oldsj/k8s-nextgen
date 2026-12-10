// A layer on broken.ts that fixes one of its five breaks: orders is told where its database
// is. When orders becomes ready, shop's diagnosis ends by itself; shop is not changed.
import { orders } from "./broken";

override(orders, { env: { DB_HOST: "db.internal" } });
