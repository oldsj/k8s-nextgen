package h

// A configuration ships its own package named "os" in a vendor folder.
import "os"

var Data, _ = os.ReadFile("go.mod")
