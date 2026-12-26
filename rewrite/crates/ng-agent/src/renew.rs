//! What runs on another `runsc` than this node's own is started again on its own, one instance after
//! the other (ADR 0020). **This release does not:** nothing says yet which `runsc` started what.

use crate::node::Node;

/// Goes on with it. The link calls this in a session, each time that something was said or came.
pub fn go_on(_: &Node) {}
