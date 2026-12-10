// HOSTILE: an array that doubles for ever. The heap watchdog stops it at the run's memory limit.
let a: number[] = [1];
while (true) {
  a = a.concat(a);
}
