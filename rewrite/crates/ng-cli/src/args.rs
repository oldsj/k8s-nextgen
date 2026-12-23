//! The arguments of one command. A message here never repeats a value: it could be a secret
//! that was typed in the wrong place.

use crate::fail::Fail;
use crate::table::Command;
use ng_apitypes::Id;
use std::collections::BTreeMap;
use std::time::Duration;

pub struct Args {
    command: &'static Command,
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
    /// Flags and words come in any order.
    pub fn parse(command: &'static Command, given: &[String]) -> Result<Args, Fail> {
        let mut args = Args {
            command,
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
            let flag = command.flags.iter().find(|f| f.name == name);
            let value = match flag {
                Some(f) if !f.value.is_empty() => {
                    let value = inline
                        .or_else(|| it.next().cloned())
                        .filter(|v| !v.is_empty());
                    value.ok_or_else(|| Fail::usage(format!("{name} needs a value")))?
                }
                Some(_) if inline.is_none() => String::new(),
                Some(_) | None => {
                    let known: Vec<&str> = command.flags.iter().map(|f| f.name).collect();
                    let and = if known.is_empty() { "" } else { " and " };
                    return Err(Fail::usage(format!(
                        "{} takes {}{and}--json, and was given another flag",
                        command.name,
                        known.join(", ")
                    )));
                }
            };
            if args.flags.insert(name.to_owned(), value).is_some() {
                return Err(Fail::usage(format!("{name} is given twice")));
            }
        }
        Ok(args)
    }

    pub fn command(&self) -> &'static Command {
        self.command
    }

    pub fn get(&self, flag: &str) -> Option<&str> {
        self.flags.get(flag).map(String::as_str)
    }

    pub fn has(&self, switch: &str) -> bool {
        self.flags.contains_key(switch)
    }

    pub fn need(&self, flag: &str, what: &str) -> Result<&str, Fail> {
        self.get(flag)
            .ok_or_else(|| Fail::usage(format!("{} needs {flag} {what}", self.command.name)))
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
            .map_err(|_| Fail::usage(format!("{} {takes}", self.command.name)))
    }

    /// The command's first word, and one or more after it.
    pub fn first_and_more(&self, what: &str) -> Result<(&str, &[String]), Fail> {
        match self.words.split_first() {
            Some((first, more)) if !more.is_empty() => Ok((first, more)),
            Some(_) | None => Err(Fail::usage(format!("{} takes {what}", self.command.name))),
        }
    }

    /// The number that a flag must have.
    pub fn number(&self, flag: &str, what: &str) -> Result<u64, Fail> {
        let text = self.need(flag, what)?;
        text.parse()
            .map_err(|_| Fail::usage(format!("{flag} takes a number")))
    }

    /// The identity of an earlier request, if the person gave one.
    pub fn request(&self) -> Result<Option<Id>, Fail> {
        let read = |id: &str| {
            id.parse().map_err(|_| {
                Fail::usage("--request-id takes the identity that an earlier command printed")
            })
        };
        self.get("--request-id").map(read).transpose()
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
    use crate::table::find;

    #[test]
    fn no_message_repeats_what_was_typed() {
        let read = |words: &[&str]| {
            let words: Vec<String> = words.iter().map(|w| (*w).to_owned()).collect();
            let (command, n) = find(&words).expect("a command");
            Args::parse(command, &words[n..])
        };
        for words in [
            &["apply", "--token", "s3cret"][..],
            &["apply", "--token=s3cret"],
            &["apply", "--tokn=s3cret"],
            &["apply", "-s3cret"],
            &["apply", "--plan=s3cret"],
            &["node", "list", "--s3cret"],
        ] {
            let fail = read(words).err().expect("refused");
            assert!(!fail.to_string().contains("s3cret"), "{fail}");
        }
        let Ok(args) = read(&["get", "workload", "s3cret", "more"]) else {
            panic!("not read");
        };
        let fail = args.exactly::<2>("KIND NAME").expect_err("too many");
        assert!(!fail.to_string().contains("s3cret"), "{fail}");
    }
}
