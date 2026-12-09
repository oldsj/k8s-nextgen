package h

import "time"

func init() { panic("the time is " + time.Now().Format(time.Kitchen)) }
