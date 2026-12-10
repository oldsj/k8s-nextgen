// A file that catches the engine's interrupt and carries on.
let n = 0;
for (;;) { try { for (;;) n++; } catch (e) { n = 0; } finally { continue; } }
