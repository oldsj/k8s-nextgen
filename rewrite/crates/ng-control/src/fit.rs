//! What a workload asks of a node, and what each node can give it: for the controller that places
//! it, and for the one that says why it is on none.

use crate::{NodeNow, Seen, View, id_text, parse_id};
use ng_decide::copies::{Fact, IDENTITIES, NAMING};
use ng_decide::instances::{Node, NodeState, On, Seen as Told, Volume};
use ng_model::Id;
use ng_nodeproto::v1::Delivers;
use serde_json::{Map, Value as Json};

/// What the view's workload declares now of the facts its placement holds.
pub(crate) fn declared(v: &View<'_>, placement: &Seen) -> Vec<(String, Fact)> {
    facts(v.object(), placement, &identities(v))
}

/// The facts a placement holds of the view's workload.
pub(crate) fn placed(v: &View<'_>, placement: &Seen) -> Vec<(String, Fact)> {
    facts(placement, v.object(), placement.value(IDENTITIES))
}

/// What both have by one name, in what is declared that a controller reads of each, and which
/// objects its names mean.
fn facts(of: &Seen, and: &Seen, identities: &Json) -> Vec<(String, Fact)> {
    let both = of.fields().iter().filter(|(name, _)| and.fields().contains_key(*name)).map(|(name, v)| (name.as_str(), v));
    both.chain([(IDENTITIES, identities)]).map(|(name, v)| (name.to_owned(), if v.is_null() { Fact::Absent } else { Fact::Json(v.to_string()) })).collect()
}

/// The identities of the objects that the view's workload names, as a placement keeps them.
pub(crate) fn identities(v: &View<'_>) -> Json {
    let of = |(field, kind)| v.refers(v.object(), field).into_iter().map(move |(name, id)| (format!("{kind}.{name}"), Json::from(id_text(id))));
    NAMING.into_iter().flat_map(of).collect::<Map<_, _>>().into()
}

/// The object that a name in a placement's facts means. None: the placement has none by it.
pub fn meant(placement: &Seen, kind: &str, name: &str) -> Option<Id> {
    parse_id(placement.value(IDENTITIES)[format!("{kind}.{name}")].as_str()?)
}

/// What a workload asks for that not every node can give, by the names it asks in.
fn asks(w: &Seen) -> Vec<(&'static str, Delivers)> {
    const OF: [(&str, Delivers); 8] = [
        ("scratch", Delivers::Scratch),
        ("files", Delivers::Files),
        ("secrets", Delivers::Secrets),
        ("secret_versions", Delivers::Secrets),
        ("registry", Delivers::Secrets),
        ("mounts", Delivers::Volumes),
        ("calls", Delivers::Calls),
        ("outside", Delivers::Outside),
    ];
    let some = |v: &Json| match v {
        Json::Array(a) => !a.is_empty(),
        Json::Object(o) => !o.is_empty(),
        Json::String(s) => !s.is_empty(),
        Json::Null | Json::Bool(_) | Json::Number(_) => false,
    };
    let ipv4 = w.value("ports").as_array().into_iter().flatten().any(|p| p["ipv4"] == Json::Bool(true));
    OF.into_iter().filter(|(field, _)| some(w.value(field))).chain(ipv4.then_some(("a port on IPv4 alone", Delivers::Ipv4Relay))).collect()
}

/// The node that a row of the view refers to, as decisions have it. A live row always has one.
pub(crate) fn on(v: &View<'_>, row: &Seen) -> On {
    On { id: v.node_of(row).map_or([0; 16], |id| id.0), name: row.text("node").to_owned() }
}

/// The volumes a workload mounts, each with the node it is fixed on. `in_use` is told of one that an
/// instance of another has there.
pub(crate) fn volumes(v: &View<'_>, in_use: impl Fn(&Seen, Id) -> bool) -> Vec<Volume> {
    let node = |x: &Seen| v.all("volume_node").iter().find(|n| n.target == Some(x.id)).map(|n| on(v, n));
    let volume = |x: &Seen| {
        let node = node(x);
        Volume { name: x.name.clone(), bytes: x.int("size"), in_use: node.as_ref().is_some_and(|on| in_use(x, Id(on.id))), node }
    };
    v.all("volume").iter().map(volume).collect()
}

/// Every node of the cluster, for the view's workload. `told` is what a node that is heard says of
/// its instance.
pub(crate) fn nodes(v: &View<'_>, told: impl Fn(&NodeNow<'_>) -> Option<Told>) -> Vec<Node> {
    let (w, placement) = (v.object(), v.its("placement").next());
    let asked = asks(w);
    let charged = placement.and_then(|p| Some((v.node_of(p)?, p.int("charge"))));
    let node = |n: NodeNow<'_>| Node {
        id: n.row.id.0,
        name: n.row.name.clone(),
        state: match n.state {
            // None of the live ones is gone.
            crate::NodeState::NotYet | crate::NodeState::Gone => NodeState::NotYet,
            crate::NodeState::Silent { .. } => NodeState::Silent,
            crate::NodeState::Heard { .. } => NodeState::Heard(told(&n)),
        },
        runs_class: n.classes.iter().any(|c| c == w.text("isolation")),
        lacks: asked.iter().filter(|(_, d)| !n.delivers.contains(d)).map(|(what, _)| (*what).to_owned()).collect(),
        free: n.free,
        charged: charged.filter(|(on, _)| *on == n.row.id).map_or(0, |(_, charge)| charge),
        volumes: n.volumes,
    };
    v.nodes().map(node).collect()
}
