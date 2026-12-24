//! Asks one server outside once, as `ngd` does, and says what came of it: `outward URL [ROOTS]`,
//! where ROOTS is a file of certificates to trust in place of this machine's own. It is for a try
//! of the client where `ngd` runs, under the limits of `ngd`'s unit.
#![forbid(unsafe_code)]

use hyper::Request;
use hyper::body::Bytes;
use std::error::Error;

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn Error>> {
    let mut args = std::env::args().skip(1);
    let url = args.next().ok_or("outward URL [ROOTS]")?;
    let roots = args.next().map(std::fs::read_to_string).transpose()?;
    let answer = ng_outside::Client::new(roots).await?.send(Request::get(url).body(Bytes::new())?).await?;
    println!("{}, {} bytes", answer.status(), answer.body().len());
    Ok(())
}
