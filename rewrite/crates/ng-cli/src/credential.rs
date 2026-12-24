//! The credential file: where the control plane is, the authority to trust there, and the token.
//! It is the only way to give a token. No message here holds anything from inside the file: a
//! token may stand where another value should.

use crate::fail::Fail;
use ng_apitypes::Credential;
use ng_crypto::{Pin, Pins};
use std::borrow::Cow;
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

pub struct Trusted {
    /// `ADDRESS:PORT`.
    pub server: String,
    pub pins: Pins,
    /// The same, as the file has them.
    pub authority: Vec<String>,
    pub token: String,
    /// The path of the tenant to use when the command names none.
    pub tenant: Option<String>,
    pub file: PathBuf,
}

/// How a person gets a file of their own from the one that an install left, to type as it is.
pub const COPY: &str = r#"mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/nextgen" && sudo install -m 600 -o "$(id -u)" /etc/nextgen/credential "${XDG_CONFIG_HOME:-$HOME/.config}/nextgen/credential""#;

/// The file this command reads: the one that is named, else the person's own, else the one that
/// an install left on this machine. An own file wins also when it is of no use.
pub fn path() -> Result<PathBuf, Fail> {
    if let Some(file) = std::env::var_os("NEXTGEN_CREDENTIAL").filter(|f| !f.is_empty()) {
        return Ok(PathBuf::from(file));
    }
    let set = |name| {
        std::env::var_os(name)
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
    };
    let config = set("XDG_CONFIG_HOME").or_else(|| set("HOME").map(|home| home.join(".config")));
    let own = config.map(|c| c.join("nextgen/credential"));
    let gone = |file: &Path| {
        file.symlink_metadata()
            .is_err_and(|e| e.kind() == ErrorKind::NotFound)
    };
    let left = Path::new(ng_install::CREDENTIAL);
    match own {
        Some(own) if !gone(&own) || gone(left) => Ok(own),
        None if gone(left) => Err(Fail::usage(
            "no credential: name its file in NEXTGEN_CREDENTIAL",
        )),
        Some(_) | None => Ok(left.to_owned()),
    }
}

/// A text whose next command runs as it stands: with `sudo` where the credential in use is the one
/// that an install left, which root alone reads.
pub fn as_typed(text: &str) -> Cow<'_, str> {
    let bare = ["next: ", "to end it: "].map(|head| format!("{head}nextgen "));
    let of_root = || path().is_ok_and(|p| p == Path::new(ng_install::CREDENTIAL));
    if !bare.iter().any(|b| text.contains(b)) || !of_root() {
        return Cow::Borrowed(text);
    }
    let with = |text: String, b: &String| text.replace(b, &b.replace("nextgen", "sudo nextgen"));
    Cow::Owned(bare.iter().fold(text.to_owned(), with))
}

pub fn load() -> Result<Trusted, Fail> {
    read(path()?)
}

pub fn read(file: PathBuf) -> Result<Trusted, Fail> {
    let shown = file.display().to_string();
    let bad = |why: String| Fail::usage(format!("the credential file {shown} {why}"));
    let mut open = match File::open(&file) {
        Ok(open) => open,
        Err(e) if e.kind() == ErrorKind::NotFound => {
            return Err(bad("is not there. Ask whoever runs the cluster for one, save it there with mode 0600, or name it in NEXTGEN_CREDENTIAL".into()));
        }
        Err(e)
            if e.kind() == ErrorKind::PermissionDenied
                && file == Path::new(ng_install::CREDENTIAL) =>
        {
            return Err(bad(format!(
                "is what an install left here, and root alone reads it\n\
                 next: the same command with sudo, or have root copy it for you:\n  {COPY}"
            )));
        }
        Err(e) => return Err(bad(format!("cannot be read: {e}"))),
    };
    let meta = open
        .metadata()
        .map_err(|e| bad(format!("cannot be read: {e}")))?;
    if !meta.is_file() {
        return Err(bad("is not a regular file".into()));
    }
    if meta.permissions().mode() & 0o077 != 0 {
        return Err(bad(format!(
            "can be read by others, so it is not used. Close it: chmod 600 {shown}. If someone may have read it, ask for a new token"
        )));
    }
    let mut text = String::new();
    open.by_ref()
        .take(1 << 16)
        .read_to_string(&mut text)
        .map_err(|_| bad("is not text".into()))?;
    parse(&text, &file).map_err(|why| bad(why.to_owned()))
}

fn parse(text: &str, file: &Path) -> Result<Trusted, &'static str> {
    let Credential { server, authority, token, tenant } = serde_json::from_str(text)
        .map_err(|_| "is not a credential: it is JSON with server (ADDRESS:PORT), authority (a list of pins), token and, if you like, tenant, and nothing else")?;
    let pins: Option<Vec<Pin>> = authority.iter().map(|p| p.parse().ok()).collect();
    let pins = pins.ok_or("has an authority that is no pin: `sha384:` and 96 hex digits")?;
    let pins = Pins::new(pins).ok_or("names no authority, so there is no server to trust")?;
    // It goes into a header as it is.
    if token.is_empty() || !token.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("holds no token, or one that is not plain text");
    }
    // These two are printed, so neither may be a token in the wrong place: one has no port, and is
    // longer than a name.
    let port = server.rsplit_once(':').map(|(_, port)| port.parse::<u16>());
    if !matches!(port, Some(Ok(_))) || !server.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("names no server: it is ADDRESS:PORT");
    }
    let tenant = tenant.as_deref().map(crate::args::tenant_path);
    let name = |part: &str| {
        let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
        (1..=63).contains(&part.len()) && part.bytes().all(plain)
    };
    if tenant.as_ref().is_some_and(|t| !t.split('/').all(name)) {
        return Err("names a tenant that is no path, such as root/home");
    }
    Ok(Trusted {
        server,
        pins,
        authority,
        token,
        tenant,
        file: file.to_owned(),
    })
}

#[cfg(test)]
mod tests {
    use super::parse;

    #[test]
    fn a_wrong_file_is_refused_and_not_repeated() {
        let pin = format!("sha384:{}", "0a".repeat(48));
        let good =
            format!(r#"{{"server": "[::1]:7643", "authority": ["{pin}"], "token": "s3cret"}}"#);
        let parse = |text: &str| parse(text, std::path::Path::new("credential")).map(|t| t.tenant);
        assert_eq!(parse(&good), Ok(None));
        let home = good.replace("\"token\"", "\"tenant\": \"home\", \"token\"");
        assert_eq!(parse(&home), Ok(Some("root/home".to_owned())));
        let wrong = [
            r#""s3cret""#.to_owned(),
            good.replace(&pin, "s3cret"),
            good.replace(&format!("[\"{pin}\"]"), "\"s3cret\""),
            good.replace(&format!("\"{pin}\""), ""),
            good.replace("s3cret", ""),
            good.replace("s3cret", r"s3cret\r\nX: y"),
            good.replace("token", "s3cret"),
            good.replace("[::1]:7643", "s3cret"),
            home.replace("home", &"s3cret".repeat(11)),
        ];
        for text in wrong {
            let why = parse(&text).map(|_| ()).expect_err(&text);
            assert!(!why.contains("s3cret"), "{why}");
        }
    }
}
