package h

func init() {
	b := []int{1}
	for {
		b = append(b, b...)
	}
}
