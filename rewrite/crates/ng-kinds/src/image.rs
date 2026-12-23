//! How an image is named, and which images a registry's login is given for. The program that asks a
//! registry splits a name in the same way, and a test there holds the two to each other: were they
//! to differ, a login could go to another host than the one it was declared for.

/// Docker Hub's name in an image, the older one, and where an image with no registry in its name is.
const HUB: &str = "docker.io";
const HUB_BEFORE: &str = "index.docker.io";

/// What an image is named by in its repository.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum By<'a> {
    /// What comes after `sha256:`.
    Digest(&'a str),
    Tag(&'a str),
}

/// `REPOSITORY@sha256:DIGEST`, `REPOSITORY:TAG`, or a repository, whose tag is then `latest`.
pub fn image(text: &str) -> (&str, By<'_>) {
    if let Some((repository, digest)) = text.split_once("@sha256:") {
        return (repository, By::Digest(digest));
    }
    match text.rsplit_once(':') {
        // A colon before a slash is a registry's port.
        Some((repository, tag)) if !tag.contains('/') => (repository, By::Tag(tag)),
        Some(_) | None => (text, By::Tag("latest")),
    }
}

/// A registry's host, as an image has it, and what comes after it.
fn split(name: &str) -> Option<(&str, &str)> {
    let (host, path) = name.split_once('/').unwrap_or((name, ""));
    let named = host.contains(['.', ':']) || host == "localhost";
    named.then_some((if host == HUB_BEFORE { HUB } else { host }, path))
}

/// Whether an image of this repository is at or below a registry's address, `HOST`, `HOST:PORT` or
/// either with a path.
pub fn covers(address: &str, repository: &str) -> bool {
    let Some((registry, above)) = split(address) else { return false };
    // A name with no slash in it has no registry, whatever else is in it.
    let (host, path) = split(repository).filter(|_| repository.contains('/')).unwrap_or((HUB, repository));
    let official = if host == HUB && !path.contains('/') { format!("library/{path}") } else { path.to_owned() };
    let below = official.strip_prefix(above).is_some_and(|rest| above.is_empty() || rest.is_empty() || rest.starts_with('/'));
    registry == host && below
}

/// Why a text is no address of a registry, in the one form each has.
pub fn address_fault(address: &str) -> Option<String> {
    let edge = |c: Option<char>| c.is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit());
    let plain = |part: &str, more: &[char]| {
        edge(part.chars().next()) && edge(part.chars().next_back()) && part.chars().all(|c| edge(Some(c)) || more.contains(&c))
    };
    let good = split(address).is_some_and(|(registry, path)| {
        let (host, port) = registry.split_once(':').map_or((registry, None), |(h, p)| (h, Some(p)));
        let port = port.is_none_or(|p| p.parse::<u16>().is_ok_and(|n| n > 0 && n.to_string() == p));
        let path = path.is_empty() && !address.ends_with('/') || path.split('/').all(|part| plain(part, &['.', '_', '-']));
        port && path && host.split('.').all(|label| label.len() <= 63 && plain(label, &['-']))
    });
    (!good).then(|| format!("{address:?} is no registry's address: write HOST or HOST:PORT, with a path below it or none, such as ghcr.io/acme, in lowercase and with no https://"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_image_is_a_digest_or_a_tag() {
        let digest = "ab".repeat(32);
        assert_eq!(image(&format!("a.example:5000/x/page@sha256:{digest}")), ("a.example:5000/x/page", By::Digest(&digest)));
        assert_eq!(image("a.example:5000/x/page"), ("a.example:5000/x/page", By::Tag("latest")));
        assert_eq!(image("a.example:5000/x/page:2"), ("a.example:5000/x/page", By::Tag("2")));
        assert_eq!(image("page"), ("page", By::Tag("latest")));
    }

    #[test]
    fn a_login_is_for_what_is_at_or_below_its_address() {
        for (address, repository) in [
            ("a.example", "a.example/page"),
            ("a.example/team", "a.example/team"),
            ("a.example/team", "a.example/team/page"),
            ("a.example:5000/team", "a.example:5000/team/page"),
            ("docker.io", "page"),
            ("docker.io/library", "page"),
            ("docker.io/team", "team/page"),
            ("index.docker.io/team", "docker.io/team/page"),
        ] {
            assert!(address_fault(address).is_none() && covers(address, repository), "{address} {repository}");
        }
        for (address, repository) in [
            ("a.example/team", "a.example/teams/page"),
            ("a.example/team", "a.example/other/page"),
            ("a.example/team/page", "a.example/team"),
            ("a.example", "b.example/page"),
            ("a.example", "a.example:5000/page"),
            ("a.example", "a.example.b.example/page"),
            ("a.example", "b.example/a.example/page"),
            // With no slash it is an image of Docker Hub, whatever it looks like.
            ("a.example", "a.example"),
            ("a.example", "page"),
            ("docker.io/team", "page"),
        ] {
            assert!(!covers(address, repository), "{address} {repository}");
        }
        for address in ["", "team", "https://a.example", "a.example/", "a.example//x", "a.example/..", "A.example", "a.example/X", "a.example:0", "a.example:", "a.example:080", "a.example/x:1", "a..example", "me@a.example"] {
            assert!(address_fault(address).is_some(), "{address:?}");
        }
    }
}
