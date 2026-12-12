package main

const (
	agentUsage     = "agent --server URL [--authority PIN] --node NAME --token T --dir DIR [--image-cache DIR] [--volume-group VG [--adopt-volume NAME]...] [--gateway-user USER] [--ipv4-pool CIDR] [--runsc PATH] | agent drain [--dir DIR] | agent clean | agent volumes --volume-group VG [--json]   (the node agent; Linux only)"
	superviseUsage = "supervise [--wait] DIR/exec/ID   (started by the agent, one per execution)"
)
