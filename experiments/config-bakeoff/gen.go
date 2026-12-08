package main

// gen.go: writes a synthetic configuration of n workloads in each language,
// for the timing runs. The three texts describe the same objects:
//   - n/10 secrets (at least one)
//   - n workloads on the shared "web service" default; each has an image,
//     a replica count, sometimes its own memory, one env var from a secret
//     and one literal, and (except the first) calls the workload before it.

import (
	"crypto/sha256"
	"fmt"
	"strings"
)

func generate(lang string, n int) string {
	var b strings.Builder
	secrets := max(n/10, 1)

	switch lang {
	case "cue":
		b.WriteString("#WebService: {\n\t...\n\tpriority: *\"standard\" | _\n\tmemory:   *768Mi | _\n}\n\n")
	case "starlark":
		b.WriteString("def web_service(name, **fields):\n    merged = {\"priority\": \"standard\", \"memory\": \"768Mi\"}\n    merged.update(fields)\n    return workload(name, **merged)\n\n")
	case "hcl":
		b.WriteString("locals {\n  web_service = {\n    priority = \"standard\"\n    memory   = \"768Mi\"\n  }\n}\n\n")
	}

	for i := 0; i < secrets; i++ {
		name := fmt.Sprintf("secret-%05d", i)
		switch lang {
		case "cue":
			fmt.Fprintf(&b, "Secret: %q: {}\n", name)
		case "starlark":
			fmt.Fprintf(&b, "secret_%05d = secret(%q)\n", i, name)
		case "hcl":
			fmt.Fprintf(&b, "secret %q {}\n", name)
		}
	}
	b.WriteString("\n")

	for i := 0; i < n; i++ {
		name := fmt.Sprintf("svc-%05d", i)
		image := fmt.Sprintf("registry.example/%s@sha256:%x", name, sha256.Sum256([]byte(name)))
		replicas := 1 + i%5
		ownMemory := i%3 == 0 // every third workload sets its own memory
		sec := i % secrets
		secName := fmt.Sprintf("secret-%05d", sec)
		prev := fmt.Sprintf("svc-%05d", i-1)

		switch lang {
		case "cue":
			fmt.Fprintf(&b, "Workload: %q: #WebService & {\n\timage:    %q\n\treplicas: %d\n", name, image, replicas)
			if ownMemory {
				b.WriteString("\tmemory:   1Gi\n")
			}
			fmt.Fprintf(&b, "\tenv: {\n\t\tDB_PASSWORD: {ref: {kind: \"Secret\", name: %q, key: \"password\"}}\n\t\tLOG_LEVEL: \"info\"\n\t}\n", secName)
			if i > 0 {
				fmt.Fprintf(&b, "\tcalls: [{ref: {kind: \"Workload\", name: %q}}]\n", prev)
			}
			b.WriteString("}\n")
		case "starlark":
			fmt.Fprintf(&b, "svc_%05d = web_service(\n    %q,\n    image = %q,\n    replicas = %d,\n", i, name, image, replicas)
			if ownMemory {
				b.WriteString("    memory = \"1Gi\",\n")
			}
			fmt.Fprintf(&b, "    env = {\n        \"DB_PASSWORD\": secret_%05d.key(\"password\"),\n        \"LOG_LEVEL\": \"info\",\n    },\n", sec)
			if i > 0 {
				fmt.Fprintf(&b, "    calls = [svc_%05d],\n", i-1)
			}
			b.WriteString(")\n")
		case "hcl":
			fmt.Fprintf(&b, "workload %q {\n  defaults = local.web_service\n  image    = %q\n  replicas = %d\n", name, image, replicas)
			if ownMemory {
				b.WriteString("  memory   = \"1Gi\"\n")
			}
			fmt.Fprintf(&b, "  env = {\n    DB_PASSWORD = key(secret.%s, \"password\")\n    LOG_LEVEL   = \"info\"\n  }\n", secName)
			if i > 0 {
				fmt.Fprintf(&b, "  calls = [workload.%s]\n", prev)
			}
			b.WriteString("}\n")
		}
	}
	return b.String()
}
