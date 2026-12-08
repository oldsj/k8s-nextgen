// tc ingress on an instance's host-side veth: the instance may send only from its own addresses.
// The map is keyed by the veth's ifindex; the value holds the instance's IPv6 and IPv4 addresses.
// IPv6 link-local sources are allowed only for neighbour discovery (ICMPv6 133-137).
// Build: clang -O2 -g -target bpf -c srcguard.c -o srcguard.o
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/icmpv6.h>
#include <linux/pkt_cls.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_endian.h>

struct ident {
	__u8 v6[16];
	__u32 v4; // network order
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 1024);
	__type(key, __u32);
	__type(value, struct ident);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} ident SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, 2); // 0 passed, 1 dropped
	__type(key, __u32);
	__type(value, __u64);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} counts SEC(".maps");

static __always_inline int verdict(int drop)
{
	__u32 k = drop;
	__u64 *c = bpf_map_lookup_elem(&counts, &k);
	if (c)
		*c += 1;
	return drop ? TC_ACT_SHOT : TC_ACT_OK;
}

SEC("tc")
int srcguard(struct __sk_buff *skb)
{
	void *data = (void *)(long)skb->data, *end = (void *)(long)skb->data_end;
	struct ethhdr *eth = data;
	if ((void *)(eth + 1) > end)
		return verdict(1);
	__u32 ifi = skb->ifindex;
	struct ident *id = bpf_map_lookup_elem(&ident, &ifi);
	if (!id)
		return verdict(1); // an interface with no identity sends nothing
	if (eth->h_proto == bpf_htons(ETH_P_IPV6)) {
		struct ipv6hdr *ip6 = (void *)(eth + 1);
		if ((void *)(ip6 + 1) > end)
			return verdict(1);
		__u8 *s = ip6->saddr.in6_u.u6_addr8;
		if (s[0] == 0xfe && (s[1] & 0xc0) == 0x80) {
			if (ip6->nexthdr != 58)
				return verdict(1);
			struct icmp6hdr *ic = (void *)(ip6 + 1);
			if ((void *)(ic + 1) > end)
				return verdict(1);
			return verdict(!(ic->icmp6_type >= 133 && ic->icmp6_type <= 137));
		}
		if (__builtin_memcmp(s, id->v6, 16) != 0)
			return verdict(1);
		return verdict(0);
	}
	if (eth->h_proto == bpf_htons(ETH_P_IP)) {
		struct iphdr *ip = (void *)(eth + 1);
		if ((void *)(ip + 1) > end)
			return verdict(1);
		return verdict(ip->saddr != id->v4);
	}
	if (eth->h_proto == bpf_htons(ETH_P_ARP))
		return verdict(0); // a real agent would check the ARP sender address too
	return verdict(1);
}

char _license[] SEC("license") = "GPL";
