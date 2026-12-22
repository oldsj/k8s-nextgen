//! The client end, for `scripts/tls.sh`: connects as every program of ours does, sends what is
//! on its standard input, and prints what comes back.
//!
//! ```text
//! tls-client ADDRESS PIN PROTOCOL
//! ```
//!
//! Exits 0 when the server closed cleanly, 3 when its authority is not the one pinned, 1 when
//! there was no connection for another reason.

use ng_crypto::{ClientStream, ClientTls, ConnectError, Pin};
use std::error::Error;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::process::ExitCode;
use std::time::Duration;

fn run(address: &str, pin: &str, protocol: &str) -> Result<(), Box<dyn Error>> {
    let mut request = Vec::new();
    std::io::stdin().read_to_end(&mut request)?;
    let tls = ClientTls::new(pin.parse::<Pin>()?.into(), protocol.as_bytes())?;
    let socket = TcpStream::connect(address)?;
    socket.set_read_timeout(Some(Duration::from_secs(10)))?;
    let mut stream = ClientStream::connect(socket, &tls)?;
    stream.write_all(&request)?;
    stream.flush()?;
    let mut answer = Vec::new();
    stream.read_to_end(&mut answer)?;
    std::io::stdout().write_all(&answer)?;
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [address, pin, protocol] = &args[..] else {
        eprintln!("usage: tls-client ADDRESS PIN PROTOCOL");
        return ExitCode::from(2);
    };
    match run(address, pin, protocol) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("tls-client: {e}");
            let pinned = matches!(e.downcast_ref(), Some(ConnectError::NotPinned(_)));
            ExitCode::from(if pinned { 3 } else { 1 })
        }
    }
}
