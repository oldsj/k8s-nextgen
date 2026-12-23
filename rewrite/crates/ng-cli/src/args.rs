//! The arguments of one command. A message here never repeats a value: it could be a secret
//! that was typed in the wrong place.

use crate::fail::Fail;
use std::collections::BTreeMap;
use std::time::Duration;

#[derive(Debug)]
pub struct Args {
    command: String,
    pub words: Vec<String>,
    flags: BTreeMap<String, String>,
}

/// A tenant's path. `home` is short for `root/home`.
pub fn tenant_path(t: &str) -> String {
    if t == "root" || t.starts_with("root/") {
        t.to_owned()
    } else {
        format!("root/{t}")
    }
}

impl Args {
    /// `values` are the flags that take one; `switches` take none. Flags and words come in any
    /// order.
    pub fn parse(
        command: &str,
        given: &[String],
        values: &[&str],
        switches: &[&str],
    ) -> Result<Args, Fail> {
        let mut args = Args {
            command: command.to_owned(),
            words: Vec::new(),
            flags: BTreeMap::new(),
        };
        let mut it = given.iter();
        while let Some(word) = it.next() {
            if !word.starts_with('-') {
                args.words.push(word.clone());
                continue;
            }
            let (name, inline) = word
                .split_once('=')
                .map_or((word.as_str(), None), |(n, v)| (n, Some(v.to_owned())));
            if name == "--token" {
                return Err(Fail::usage(
                    "--token is refused: every user of this machine can see a command's arguments, and the shell keeps them. \
                     Put the token in a credential file and name the file in NEXTGEN_CREDENTIAL",
                ));
            }
            let value = if values.contains(&name) {
                let value = inline
                    .or_else(|| it.next().cloned())
                    .filter(|v| !v.is_empty());
                value.ok_or_else(|| Fail::usage(format!("{name} needs a value")))?
            } else if switches.contains(&name) && inline.is_none() {
                String::new()
            } else {
                let known: Vec<&str> = values.iter().chain(switches).copied().collect();
                return Err(Fail::usage(format!(
                    "{command} takes {} and --json, and was given another flag",
                    known.join(", ")
                )));
            };
            if args.flags.insert(name.to_owned(), value).is_some() {
                return Err(Fail::usage(format!("{name} is given twice")));
            }
        }
        Ok(args)
    }

    pub fn get(&self, flag: &str) -> Option<&str> {
        self.flags.get(flag).map(String::as_str)
    }

    pub fn has(&self, switch: &str) -> bool {
        self.flags.contains_key(switch)
    }

    pub fn need(&self, flag: &str, what: &str) -> Result<&str, Fail> {
        self.get(flag)
            .ok_or_else(|| Fail::usage(format!("{} needs {flag} {what}", self.command)))
    }

    /// The path of the tenant that `--tenant` names, else the credential's.
    pub fn tenant(&self, credential: Option<&str>) -> Result<String, Fail> {
        match (self.get("--tenant"), credential) {
            (None, Some(tenant)) => Ok(tenant.to_owned()),
            (_, _) => self
                .need("--tenant", "T, the tenant's path, such as root/home")
                .map(tenant_path),
        }
    }

    /// The command's words, exactly as many as it takes.
    pub fn exactly<const N: usize>(&self, what: &str) -> Result<[&str; N], Fail> {
        let words: Vec<&str> = self.words.iter().map(String::as_str).collect();
        let takes = if N == 0 {
            "takes no word without a flag".to_owned()
        } else {
            format!("takes {what}")
        };
        words
            .try_into()
            .map_err(|_| Fail::usage(format!("{} {takes}", self.command)))
    }

    /// `500ms`, `30s` or `5m`.
    pub fn duration(&self, flag: &str, default: Duration) -> Result<Duration, Fail> {
        let Some(text) = self.get(flag) else {
            return Ok(default);
        };
        let digits = text.trim_end_matches(|c: char| c.is_ascii_alphabetic());
        let unit = match &text[digits.len()..] {
            "ms" => Some(1),
            "s" => Some(1000),
            "m" => Some(60_000),
            _ => None,
        };
        let ms = digits
            .parse::<u32>()
            .ok()
            .zip(unit)
            .map(|(n, unit)| u64::from(n) * unit);
        ms.map(Duration::from_millis)
            .ok_or_else(|| Fail::usage(format!("{flag} takes a time such as 30s or 5m")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_message_repeats_what_was_typed() {
        let given = |words: &[&str]| words.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>();
        for words in [
            &["--token", "s3cret"][..],
            &["--token=s3cret"],
            &["--tokn=s3cret"],
            &["-s3cret"],
            &["--plan=s3cret"],
        ] {
            let fail =
                Args::parse("apply", &given(words), &["-f"], &["--plan"]).expect_err("refused");
            assert!(!fail.to_string().contains("s3cret"), "{fail}");
        }
        let args =
            Args::parse("get", &given(&["workload", "s3cret", "more"]), &[], &[]).expect("read");
        assert!(
            !args
                .exactly::<2>("KIND NAME")
                .expect_err("too many")
                .to_string()
                .contains("s3cret")
        );
    }
}
