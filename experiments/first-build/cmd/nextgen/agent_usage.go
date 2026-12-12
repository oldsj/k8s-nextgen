package main

// agentBackupUsageText is agent_backup.go's usage, here so that every system builds it.
const agentBackupUsageText = "agent backup --volume-group VG --volume NAME|ID --repo URL --credential FILE --secret-key FILE [--store ID] [--dir DIR] [--restic PATH] [--cacert FILE] [--timeout D]"

const (
	agentUsage     = "agent --server URL [--authority PIN] --node NAME [--token-file F] --dir DIR [--image-cache DIR] [--volume-group VG [--adopt-volume NAME]...] [--gateway-user USER] [--ipv4-pool CIDR] [--runsc PATH] | agent drain [--dir DIR] | agent clean | agent volumes --volume-group VG [--json] | " + agentBackupUsageText + "   (the node agent; Linux only. Its token: --token-file F or NEXTGEN_TOKEN; --token is refused)"
	superviseUsage = "supervise [--wait] DIR/exec/ID   (started by the agent, one per execution)"
)
