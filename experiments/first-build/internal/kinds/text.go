package kinds

import (
	"fmt"
	"strconv"
	"unicode/utf8"
)

// CodeText refuses text that is not valid UTF-8. Go's JSON decoder would replace each bad
// sequence with U+FFFD and store a value that is not the value sent, so it is refused instead.
const CodeText = "P0107"

// CheckText finds the first text in a JSON document that is not valid UTF-8: an invalid or
// overlong byte sequence, or a \u escape of a lone surrogate. It returns "" when all is valid.
func CheckText(doc []byte) string {
	if !utf8.Valid(doc) {
		for i := 0; i < len(doc); {
			r, n := utf8.DecodeRune(doc[i:])
			if r == utf8.RuneError && n <= 1 {
				return fmt.Sprintf("byte %d is not valid UTF-8", i)
			}
			i += n
		}
	}
	in := false
	for i := 0; i < len(doc); i++ {
		c := doc[i]
		switch {
		case !in:
			in = c == '"'
		case c == '"':
			in = false
		case c == '\\' && i+1 < len(doc):
			if doc[i+1] != 'u' {
				i++
				continue
			}
			u, ok := hex4(doc, i+2)
			if !ok {
				i++
				continue
			}
			switch {
			case u >= 0xD800 && u <= 0xDBFF:
				if i+11 < len(doc) && doc[i+6] == '\\' && doc[i+7] == 'u' {
					if l, ok := hex4(doc, i+8); ok && l >= 0xDC00 && l <= 0xDFFF {
						i += 11
						continue
					}
				}
				return fmt.Sprintf("byte %d: \\u%04x is a lone surrogate", i, u)
			case u >= 0xDC00 && u <= 0xDFFF:
				return fmt.Sprintf("byte %d: \\u%04x is a lone surrogate", i, u)
			}
			i += 5
		}
	}
	return ""
}

func hex4(b []byte, at int) (uint64, bool) {
	if at+4 > len(b) {
		return 0, false
	}
	u, err := strconv.ParseUint(string(b[at:at+4]), 16, 32)
	return u, err == nil
}
