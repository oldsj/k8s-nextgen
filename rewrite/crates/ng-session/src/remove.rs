//! The end of a node that has joined (ADR 0014). Declared, not built (P0525).

use crate::Sessions;
use ng_apitypes::{NodeRemove, Refused};
use serde_json::{Value as Json, json};

impl Sessions {
    /// Ends the node's session, its facts and its key in one turn, as the holder of the token, who must
    /// be an admin of the root. The session it has open is then refused with `Refusal::Removed`. The
    /// status and the body of the answer: a `NodeRemoved` or a `Refused`.
    pub async fn remove(&self, _token: &str, _ask: &NodeRemove) -> (u16, Json) {
        let refused = Refused { error: "error[P0525] node remove is declared, not built".to_owned(), code: Some("P0525".to_owned()), rejections: Vec::new(), retry_ms: None };
        (501, json!(refused))
    }
}
