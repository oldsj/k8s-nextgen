package h

import "net/http"

var Resp, Err = http.Get("http://example.invalid/")
