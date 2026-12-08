// Things a declarations-only check on syntax does not see.
const names = ["a", "b", "c"];
// 1. A loop with no loop statement: the callback is an arrow function (caught),
//    but a method reference is not.
names.forEach(String);
// 2. Recursion through a getter-free object method is a function (caught).
// 3. Unbounded work with no loop, function or assignment in this file:
export const big = "x".repeat(1e6).split("").map(Number).join("").padEnd(2 ** 28);
// 4. Mutation with no assignment operator:
names.push("d");
Object.assign(names, { 0: "z" });
