// A carriage return in a thrown message: it must not return the cursor and overwrite the line.
throw new Error("harmless\r  --> forged.ts:1:1   FORGED");
