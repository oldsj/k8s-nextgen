// EXPECT T0201 -: one built-in call that never ends and counts no step. The clock ends it, and knows no line.
export const reversed = Array.prototype.reverse.call({ length: 2 ** 53 - 1 });
