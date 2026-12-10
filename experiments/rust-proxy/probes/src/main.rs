//! Probes of the crates a node agent in Rust would use, each doing one operation the
//! prototype's Go agent does today. Run as root on a disposable machine:
//!
//!   probes netlink   what netns.go does with `ip`: a dummy link with a /128 and nodad, a
//!                    namespace, a veth pair with one end moved into it, a route with a source
//!   probes wg        what the network spike does with wgctrl: a WireGuard device, a peer,
//!                    then one more allowed address on that peer (a route pushed to a node)
//!   probes dns       what outside.go does with miekg/dns: a resolver on UDP and TCP that
//!                    answers declared names only
//!   probes nft       what rules.go does with `nft -f -`: a table with a set and a rule, built
//!                    as typed values
//!
//! Each prints what it did. probes.sh checks the result with ip, wg, dig and nft, and cleans up.

use std::collections::HashMap;
use std::error::Error;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::os::fd::AsRawFd;
use std::time::Duration;

use futures::TryStreamExt;

type Res = Result<(), Box<dyn Error>>;

// ---- netlink ----

async fn index(h: &rtnetlink::Handle, name: &str) -> Result<u32, Box<dyn Error>> {
    let mut links = h.link().get().match_name(name.to_string()).execute();
    Ok(links.try_next().await?.ok_or("no such link")?.header.index)
}

async fn netlink() -> Res {
    use rtnetlink::packet_route::address::{AddressAttribute, AddressFlags};
    use rtnetlink::{new_connection, LinkDummy, LinkUnspec, LinkVeth, NetworkNamespace, RouteMessageBuilder};

    let (conn, h, _) = new_connection()?;
    tokio::spawn(conn);

    // ip link add rpprobe0 type dummy; ip link set rpprobe0 up
    h.link().add(LinkDummy::new("rpprobe0").up().build()).execute().await?;
    let dummy = index(&h, "rpprobe0").await?;

    // ip addr replace fd00:7270::1/128 dev rpprobe0 nodad
    // The request has add() and replace(). "nodad" has no method: the flag goes into the
    // message by hand.
    let node: Ipv6Addr = "fd00:7270::1".parse()?;
    let mut req = h.address().add(dummy, node.into(), 128).replace();
    req.message_mut().attributes.push(AddressAttribute::Flags(AddressFlags::Nodad));
    req.execute().await?;

    // ip netns add rp-probe
    NetworkNamespace::add("rp-probe".to_string()).await?;

    // ip link add rpprobeh type veth peer name rpprobep; ip link set rpprobep netns rp-probe
    // `ip` does this in one message (peer name eth0 netns NS). The builder takes two names and
    // no namespace for the peer, so it is two messages here.
    h.link().add(LinkVeth::new("rpprobeh", "rpprobep").up().build()).execute().await?;
    let ns = std::fs::File::open("/run/netns/rp-probe")?;
    h.link().set(LinkUnspec::new_with_name("rpprobep").setns_by_fd(ns.as_raw_fd()).build()).execute().await?;

    // ip -6 route replace fd00:7270:0:1::2/128 dev rpprobeh src fd00:7270::1
    let veth = index(&h, "rpprobeh").await?;
    let route = RouteMessageBuilder::<Ipv6Addr>::new()
        .destination_prefix("fd00:7270:0:1::2".parse()?, 128)
        .output_interface(veth)
        .pref_source(node)
        .build();
    h.route().add(route).replace().execute().await?;
    println!("netlink: dummy {dummy} with {node}/128 nodad; namespace rp-probe; veth {veth} with its peer inside; one route with a source");
    Ok(())
}

// ---- WireGuard ----

fn wg() -> Res {
    use defguard_wireguard_rs::key::Key;
    use defguard_wireguard_rs::net::IpAddrMask;
    use defguard_wireguard_rs::peer::Peer;
    use defguard_wireguard_rs::{InterfaceConfiguration, Kernel, WGApi, WireguardInterfaceApi};

    let name = "rpwg0".to_string();
    let mut api = WGApi::<Kernel>::new(name.clone())?;
    api.create_interface()?;
    let key = Key::try_from([7u8; 32].as_slice())?;
    let mut peer = Peer::new(key);
    peer.endpoint = Some("192.0.2.1:51820".parse()?);
    peer.allowed_ips.push(IpAddrMask::new("fd00:7270:0:1::2".parse()?, 128));
    api.configure_interface(&InterfaceConfiguration {
        name,
        prvkey: "AAECAwQFBgcICQoLDA0OD/Dh0sO0pZaHeGlaSzwtHg8=".to_string(),
        addresses: vec![],
        port: 51999,
        peers: vec![peer.clone()],
        mtu: None,
        fwmark: None,
    })?;
    // The spike's route push is one call that adds a /128 to a peer and leaves the rest
    // (wgctrl: UpdateOnly, AllowedIPs, ReplaceAllowedIPs false). This crate always sets
    // ReplaceAllowedIps, so the whole list is sent again.
    peer.allowed_ips.push(IpAddrMask::new("fd00:7270:0:1::3".parse()?, 128));
    api.configure_peer(&peer)?;
    let host = api.read_interface_data()?;
    for p in host.peers.values() {
        println!("wg: port {} peer endpoint {:?} allowed {}", host.listen_port, p.endpoint, p.allowed_ips.len());
    }
    Ok(())
}

// ---- DNS ----

mod dns {
    use super::*;
    use hickory_proto::op::{Header, HeaderCounts, Metadata, OpCode, ResponseCode};
    use hickory_proto::rr::rdata::A;
    use hickory_proto::rr::{RData, Record, RecordType};
    use hickory_server::net::runtime::Time;
    use hickory_server::server::{Request, RequestHandler, ResponseHandler, ResponseInfo};
    use hickory_server::zone_handler::MessageResponseBuilder;
    use hickory_server::Server;

    /// The names an instance declared, and nothing else.
    pub struct Declared(pub HashMap<String, Ipv4Addr>);

    #[async_trait::async_trait]
    impl RequestHandler for Declared {
        async fn handle_request<R: ResponseHandler, T: Time>(&self, request: &Request, mut out: R) -> ResponseInfo {
            let mut meta = Metadata::response_from_request(&request.metadata);
            meta.recursion_available = true;
            let mut answers: Vec<Record> = Vec::new();
            match request.request_info() {
                Ok(info) if info.metadata.op_code == OpCode::Query => {
                    let name = info.query.name().to_string();
                    match self.0.get(name.trim_end_matches('.')) {
                        None => meta.response_code = ResponseCode::NXDomain,
                        Some(ip) if info.query.query_type() == RecordType::A => {
                            answers.push(Record::from_rdata(info.query.name().into(), 30, RData::A(A(*ip))));
                        }
                        Some(_) => {} // NOERROR, no answer
                    }
                }
                _ => meta.response_code = ResponseCode::Refused,
            }
            let none = || std::iter::empty::<&Record>();
            let resp = MessageResponseBuilder::from_message_request(request).build(meta, answers.iter(), none(), none(), none());
            match out.send_response(resp).await {
                Ok(info) => info,
                Err(_) => Header { metadata: meta, counts: HeaderCounts::default() }.into(),
            }
        }
    }

    pub async fn run() -> Res {
        let mut names = HashMap::new();
        names.insert("declared.example".to_string(), Ipv4Addr::new(192, 0, 2, 7));
        let mut server = Server::new(Declared(names));
        server.register_socket(tokio::net::UdpSocket::bind("127.0.0.1:5399").await?);
        server.register_listener(tokio::net::TcpListener::bind("127.0.0.1:5399").await?, Duration::from_secs(5), 32);
        println!("dns: resolver on 127.0.0.1:5399 for 20 s");
        tokio::time::sleep(Duration::from_secs(20)).await;
        server.shutdown_gracefully().await?;
        Ok(())
    }
}

// ---- nftables ----

fn nft() -> Res {
    use nftables::batch::Batch;
    use nftables::expr::{Expression, NamedExpression, Payload, PayloadField};
    use nftables::schema::{Chain, NfListObject, Rule, Set, SetType, SetTypeValue, Table};
    use nftables::stmt::{Match, Operator, Statement};
    use nftables::types::{NfChainPolicy, NfChainType, NfFamily, NfHook};

    // What rules.go writes as text:
    //   table inet rp_probe {
    //     set gateway { type ipv6_addr . inet_service; elements = { fd00:7270::1 . 443 } }
    //     chain output { type filter hook output priority filter; policy accept;
    //       ip6 daddr . tcp dport @gateway accept } }
    let mut b = Batch::new();
    b.add(NfListObject::Table(Table { family: NfFamily::INet, name: "rp_probe".into(), ..Default::default() }));
    b.add(NfListObject::Set(Box::new(Set {
        family: NfFamily::INet,
        table: "rp_probe".into(),
        name: "gateway".into(),
        set_type: SetTypeValue::Concatenated(vec![SetType::Ipv6Addr, SetType::InetService].into()),
        elem: Some(
            vec![Expression::Named(NamedExpression::Concat(vec![
                Expression::String("fd00:7270::1".into()),
                Expression::Number(443),
            ]))]
            .into(),
        ),
        ..Default::default()
    })));
    b.add(NfListObject::Chain(Chain {
        family: NfFamily::INet,
        table: "rp_probe".into(),
        name: "output".into(),
        _type: Some(NfChainType::Filter),
        hook: Some(NfHook::Output),
        prio: Some(0),
        policy: Some(NfChainPolicy::Accept),
        ..Default::default()
    }));
    let field = |protocol: &'static str, field: &'static str| {
        Expression::Named(NamedExpression::Payload(Payload::PayloadField(PayloadField { protocol: protocol.into(), field: field.into() })))
    };
    b.add(NfListObject::Rule(Rule {
        family: NfFamily::INet,
        table: "rp_probe".into(),
        chain: "output".into(),
        expr: vec![
            Statement::Match(Match {
                left: Expression::Named(NamedExpression::Concat(vec![field("ip6", "daddr"), field("tcp", "dport")])),
                right: Expression::String("@gateway".into()),
                op: Operator::EQ,
            }),
            Statement::Accept(None),
        ]
        .into(),
        ..Default::default()
    }));
    // This runs `nft -j -f -`: the crate writes JSON for the nft binary. It is not netlink.
    nftables::helper::apply_ruleset(&b.to_nftables())?;
    println!("nft: table inet rp_probe with one set and one rule");
    Ok(())
}

fn main() {
    let what = std::env::args().nth(1).unwrap_or_default();
    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().expect("runtime");
    let r = match what.as_str() {
        "netlink" => rt.block_on(netlink()),
        "wg" => wg(),
        "dns" => rt.block_on(dns::run()),
        "nft" => nft(),
        _ => Err("usage: probes netlink|wg|dns|nft".into()),
    };
    if let Err(e) = r {
        eprintln!("probes {what}: {e}");
        std::process::exit(1);
    }
}
