// EXPECT T0202 4: an array that doubles without end.
let a: number[] = [1];
while (true) {
  a = a.concat(a);
}
