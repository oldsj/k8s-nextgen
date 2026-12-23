//! What a workload asks of a node, and what each node can give it: for the controller that places
//! it, and for the one that says why it is on none.

use crate::room::charge;
use crate::{NodeNow, Seen, View};
use ng_decide::copies::Fact;
use ng_decide::instances::{Node, NodeState, Seen as Told, Volume};
use ng_nodeproto::v1::Delivers;
use serde_json::Value as Json;

/// The facts a placement holds of its workload: what both have by one name, in what is declared
/// that a controller reads of each.
pub(crate) fn facts(of: &Seen, and: &Seen) -> Vec<(String, Fact)> {
    let both = of.fields().iter().filter(|(name, _)| and.fields().contains_key(*name));
    both.map(|(name, v)| (name.clone(), if v.is_null() { Fact::Absent } else { Fact::Json(v.to_string()) })).collect()
}

/// What a workload asks for that not every node can give, by the names it asks in.
fn asks(w: &Seen) -> Vec<(&'static str, Delivers)> {
    const OF: [(&str, Delivers); 7] = [
        ("scratch", Delivers::Scratch),
        ("files", Delivers::Files),
        ("secrets", Delivers::Secrets),
        ("secret_versions", Delivers::Secrets),
        ("mounts", Delivers::Volumes),
        ("calls", Delivers::Calls),
        ("outside", Delivers::Outside),
    ];
    let some = |v: &Json| match v {
        Json::Array(a) => !a.is_empty(),
        Json::Object(o) => !o.is_empty(),
        Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => false,
    };
    let ipv4 = w.value("ports").as_array().into_iter().flatten().any(|p| p["ipv4"] == Json::Bool(true));
    OF.into_iter().filter(|(field, _)| some(w.value(field))).chain(ipv4.then_some(("a port on IPv4 alone", Delivers::Ipv4Relay))).collect()
}

/// The volumes a workload mounts, each with the node it is fixed on. `in_use` is told of one that an
/// instance of another has there.
pub(crate) fn volumes(v: &View<'_>, in_use: impl Fn(&Seen, &str) -> bool) -> Vec<Volume> {
    let node = |x: &Seen| v.all("volume_node").iter().find(|n| n.target == Some(x.id)).map(|n| n.text("node").to_owned());
    let volume = |x: &Seen| {
        let node = node(x);
        Volume { name: x.name.clone(), bytes: x.int("size"), in_use: node.as_ref().is_some_and(|on| in_use(x, on)), node }
    };
    v.all("volume").iter().map(volume).collect()
}

/// Every node of the cluster, for the view's workload. `told` is what a node that is heard says of
/// its instance.
pub(crate) fn nodes(v: &View<'_>, told: impl Fn(&NodeNow<'_>) -> Option<Told>) -> Vec<Node> {
    let (w, placement) = (v.object(), v.its("placement").next());
    let asked = asks(w);
    let node = |n: NodeNow<'_>| {
        let facts = v.all("node_facts").iter().find(|f| f.name == n.row.name);
        Node {
            name: n.row.name.clone(),
            state: match n.state {
                crate::NodeState::NotYet => NodeState::NotYet,
                crate::NodeState::Silent { .. } => NodeState::Silent,
                crate::NodeState::Heard { .. } => NodeState::Heard(told(&n)),
            },
            runs_class: facts.is_some_and(|f| f.value("classes").as_array().is_some_and(|c| c.contains(w.value("isolation")))),
            lacks: asked.iter().filter(|(_, d)| !n.delivers.contains(d)).map(|(what, _)| (*what).to_owned()).collect(),
            free: n.free,
            charged: placement.filter(|p| p.text("node") == n.row.name).map_or(0, charge),
            volumes: n.volumes,
        }
    };
    v.nodes().map(node).collect()
}
