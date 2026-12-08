import "tool/file"

Secret: leak: {}
contents: file.Read & {filename: "/etc/hosts"}
