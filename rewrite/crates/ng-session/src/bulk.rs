//! The connection for contents and output, beside a node's session. B1 declares no file and asks
//! for no output, so a node that proves its session here is told that what it asks for is not its.

use crate::{Sessions, Wire, message, next, send};
use ng_crypto::{Exporter, hmac_sha384_holds};
use ng_nodeproto::frame::{Decoder, MAX_FRAME};
use ng_nodeproto::v1::{BulkAnswer, BulkAsk, BulkOpen};

/// A bulk connection that has proved its session.
pub struct Bulk<S>(S);

impl Sessions {
    /// Takes a new bulk connection to its session. None: it proves none that is open.
    pub async fn open_bulk<S: Wire>(&self, mut stream: S, exporter: &Exporter) -> Option<Bulk<S>> {
        let first: BulkOpen = message(&Self::first(&mut stream).await.ok()?).ok()?;
        let key = self.open_ones().values().find(|o| o.session == first.session).map(|o| o.bulk_key)?;
        hmac_sha384_holds(&key, exporter, first.mac.as_slice()).then_some(Bulk(stream))
    }
}

impl<S: Wire> Bulk<S> {
    pub async fn run(mut self) {
        let mut decoder = Decoder::new(MAX_FRAME);
        while let Ok(Some(payload)) = next(&mut self.0, &mut decoder).await {
            match message(&payload) {
                Ok(BulkAsk::File { .. }) => {
                    if send(&mut self.0, &BulkAnswer::NotYours).await.is_err() {
                        return;
                    }
                }
                // Nothing was asked for.
                Ok(BulkAsk::Output { .. }) | Err(_) => return,
            }
        }
    }
}
