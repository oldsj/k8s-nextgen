//! Messages between the programs of one node, in the same frames, on local sockets and pipes.
//! They are of one release and never of two, so they have no version and no pin.
//!
//! What crosses from a program with no privilege to the agent is one of these and never a path,
//! a command or a user name (ADR 0032).

use crate::frame::{MAX_FRAME, frames};
use crate::bounded::{Host, UpTo};
use crate::v1::{Arch, Certificate, Exchange, Exchanged, Fault, Gateway, GatewayState, Image, ItemId, LiveSignIn, MAX_USER, Route, SignIn, User, Variable};
use crate::wire;
use ng_model::{Hash, Id};
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::num::NonZeroU16;

frames!(MAX_FRAME; ToEdge, FromEdge, ToRelay, FromRelay, ToFetch, FromFetch, ToResolver, FromResolver);

wire! {
    /// What the gateway serves, in parts, so that no frame grows with the node. A connection
    /// starts from nothing: the agent puts everything and says `Act`, and from then on sends what
    /// changed. So a gateway that starts again is right after its first `Act`.
    pub enum ToEdge {
        /// With a `Gateway` may come its two listening sockets, as the descriptors of the message
        /// that starts the frame (`SCM_RIGHTS`): for 443, then for 80. With none, the edge goes on
        /// with those it has. The agent keeps its own copies, so that connections wait in them
        /// while an edge that ended is started again.
        Put(EdgeItem),
        Drop(ItemId),
        /// All that came since the last `Act` holds from here on, at once, and none of it before.
        Act,
        /// Every instance that answers now, at any time and with no `Act`: this changes far more
        /// often than the rest. A request for a route with none of them waits or is refused.
        Ready(Vec<Id>),
        /// Answers the `Exchange` with this number.
        Exchanged { ask: u64, said: Exchanged },
    }
}

wire! {
    /// What the relay passes on.
    pub enum ToRelay {
        /// The executions on this node whose application listens on IPv4 alone, all of them. It holds at
        /// once. A connection to one that is not among them any more is cut. With it may come the relay's
        /// one listening socket, as a gateway's two come ([`ToEdge::Put`]).
        Relays(Vec<Relay>),
    }
}

wire! {
    /// What the relay says of itself: after a connection's first `Relays`, and when it changed.
    pub struct FromRelay {
        /// It has its listening socket.
        pub serves: bool,
    }
}

wire! {
    /// Where the relay takes a connection to an instance's IPv4-only port. The node's rules have
    /// judged the caller before the relay has the connection.
    #[derive(PartialEq, Eq)]
    pub struct Relay {
        /// The instance's address, which its callers use.
        pub address: Ipv6Addr,
        pub ports: Vec<NonZeroU16>,
        /// One of its executions, by its address in the node's IPv4 pool.
        pub to: Ipv4Addr,
        /// Of two executions of the instance, this one gets what is new.
        pub receives: bool,
    }
}

wire! {
    /// The items of a node's set that a gateway has a use for. An instance, a volume or a
    /// secret's value cannot be sent to it.
    pub enum EdgeItem {
        Gateway(Gateway),
        Route(Route),
        Certificate(Certificate),
        SignIn(SignIn),
        LiveSignIn(LiveSignIn),
    }
}

wire! {
    pub enum FromEdge {
        Says(Serves),
        /// Someone came back from an identity provider. The agent passes it on, and `Exchanged` back.
        Exchange(Exchange),
    }
}

wire! {
    /// What the gateway says of itself, whole: after a connection's first `Act`, and when it
    /// changed. The agent passes it on in its report.
    pub struct Serves {
        /// One with no listening sockets is `Failed`, and is served when they come.
        pub gateways: Vec<GatewayState>,
        /// As in [`Report::signed_out`](crate::v1::Report).
        pub signed_out: Vec<Id>,
    }
}

wire! {
    /// What the resolver answers, in parts, as [`ToEdge`] has what a gateway serves. It answers
    /// the names outside the cluster that an instance declared and no other name: a workload that
    /// an instance calls is in its hosts file.
    pub enum ToResolver {
        /// The machine's name servers, in their order. The first of a connection brings the two
        /// sockets on port 53 of the node's cluster address, for datagrams and for connections, as
        /// a gateway's come ([`ToEdge::Put`]).
        Servers(Vec<SocketAddr>),
        Put(Lookups),
        /// This instance's names are answered no more.
        Drop(Id),
        /// All that came since the last `Act` holds from here on, at once, and none of it before.
        Act,
        /// Of the `Open` with this number, the addresses that the instance may be told. They can be
        /// reached now. None: the node's rules could not be changed.
        Opened { ask: u64, addresses: Option<Vec<Ipv4Addr>> },
    }
}

wire! {
    /// The names one instance may look up. It is known by the address it asks from. For one with no
    /// names there is none, and no name exists for it.
    pub struct Lookups {
        pub instance: Id,
        pub address: Ipv6Addr,
        pub names: Vec<Host>,
    }
}

wire! {
    pub enum FromResolver {
        /// The addresses a name was looked up as, and for how long an answer with them holds. It
        /// answers after `Opened`, with what that says, so that the first connection is let through.
        Open { ask: u64, instance: Id, name: Host, addresses: Vec<Ipv4Addr>, for_ms: u32 },
    }
}

wire! {
    /// The order to a fetcher, its only input.
    pub struct ToFetch {
        pub image: Image,
        /// As in [`Instance`](crate::v1::Instance).
        pub private: bool,
        pub arch: Arch,
        /// Never for `build`, which reads what an image's author wrote.
        pub login: Option<Login>,
        /// The most bytes this step may take of the disk.
        pub most: u64,
    }
}

wire! {
    /// What a registry asks for.
    pub struct Login {
        pub user: String,
        pub password: crate::bounded::Secret<1, 65536>,
    }
}

wire! {
    /// Its answer, its only output beside the files in its own folder.
    pub enum FromFetch {
        /// `pull` is done: every blob of this manifest is in the folder, each checked.
        Pulled { manifest: Hash },
        /// `show` is done: this document is in the folder, for the agent to hash. It is what the
        /// image is named by, or for a tag the manifest it came to.
        Shown { document: Hash },
        /// Of `show`: the registry was not reached, or it is out of order or asked too often. Any
        /// other end is `Failed`, a refusal among them.
        Away(Fault),
        /// `build` is done: the image is one file in the folder.
        Built(Built),
        Failed(Fault),
    }
}

wire! {
    pub struct Built {
        pub manifest: Hash,
        /// The image file's own hash and size.
        pub sha256: Hash,
        pub bytes: u64,
        pub config: ImageConfig,
    }
}

wire! {
    /// What an image says about running it, with its user looked up in its own files.
    pub struct ImageConfig {
        /// Its entry point and its arguments, joined.
        pub command: Vec<String>,
        pub env: Vec<Variable>,
        pub user: User,
        /// The groups that user is in beside its own.
        pub groups: Vec<UpTo<MAX_USER>>,
        /// The folder inside the image it starts in.
        pub folder: String,
        /// The number of the signal that asks it to end.
        pub stop_signal: u8,
        /// Whether the image's `/tmp` is empty or not there: the instance then gets one in
        /// memory, with a size. Another is left as the image has it.
        pub tmp_is_empty: bool,
    }
}
