import "tool/os"

home: os.Getenv & {HOME: string}
