// The stop is caught, again and again.
for (;;) { try { for (;;) {} } catch (e) {} finally { continue; } }
