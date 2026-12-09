package h

import "os"

var Data, Err = os.ReadFile("go.mod")
var Home = os.Getenv("HOME")

func init() { panic("read " + string(Data[:10]) + "...; HOME=" + Home) }
