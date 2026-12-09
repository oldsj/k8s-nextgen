package main

const (
	agentUsage     = "agent --server URL [--authority PIN] --node NAME --token T --dir DIR [--image-cache DIR] [--volume-group VG] [--gateway-user USER] [--ipv4-pool CIDR] [--runsc PATH] | agent clean   (the node agent; Linux only)"
	superviseUsage = "supervise [--wait] DIR/exec/ID   (started by the agent, one per execution)"
)
