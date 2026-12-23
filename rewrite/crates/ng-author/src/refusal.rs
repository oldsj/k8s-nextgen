//! What the tool refuses by itself, each with a code of its own and a place in the file. The
//! codes are the first build's.

use serde::{Deserialize, Serialize};
use std::fmt::{self, Write};

/// Where something was written. In the child `file` is relative to the entry's folder; the
/// parent makes it the path as typed, and adds the line's text.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Position {
    pub file: String,
    pub line: usize,
    pub column: usize,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub text: String,
}

impl fmt::Display for Position {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&printable(&self.file))?;
        // Line 0: the file as a whole.
        if self.line > 0 {
            write!(f, ":{}:{}", self.line, self.column)
        } else {
            Ok(())
        }
    }
}

impl Position {
    /// `  --> page.ts:3:21   the line`
    pub fn pointer(&self) -> String {
        let gap = if self.text.is_empty() { "" } else { "   " };
        format!("  --> {self}{gap}{}", printable(&self.text))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Code {
    /// The file does not parse, or cannot be read.
    T0101,
    /// An import it may not make.
    T0102,
    /// It threw.
    T0103,
    /// An object declared twice.
    T0104,
    /// A reference that is no handle, or a handle of another kind.
    T0105,
    /// Too many steps, or too long.
    T0201,
    /// Too much memory.
    T0202,
    /// Calls too deep.
    T0203,
    /// More declared than a changeset holds.
    T0204,
    /// More read than the limit.
    T0205,
    /// The child ended with no result.
    T0206,
}

impl Code {
    fn help(self) -> &'static str {
        match self {
            Code::T0101 => "fix the file at the place shown",
            Code::T0102 => {
                "a source file imports only .ts and .json files in its own folder, such as \"./base\"; there are no packages"
            }
            Code::T0103 => {
                "every name must be declared, and there is no clock, randomness, environment, network, timer or console"
            }
            Code::T0104 => "keep one of the two, or change the first with override()",
            Code::T0105 => {
                "write the handle that the declaring call returned, or ref(KIND, NAME) for an object this file does not declare"
            }
            Code::T0201 => "look for a loop that does not end",
            Code::T0202 => "look for what grows: a list or a string that doubles",
            Code::T0203 => "look for a function that calls itself without end",
            Code::T0204 => "a changeset holds 1,000 objects and 8 MiB: split the file",
            Code::T0205 => {
                "a source file and its imports are at most 1,000 files, 1 MiB each and 16 MiB in all"
            }
            Code::T0206 => "the tool's own evaluator failed; nothing was sent",
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Refusal {
    pub code: Code,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<Position>,
    /// Another place that matters, and what it is: "first declared".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub also: Option<(String, Position)>,
}

impl Refusal {
    pub(crate) fn new(code: Code, message: impl Into<String>, at: Option<Position>) -> Refusal {
        Refusal {
            code,
            message: message.into(),
            at,
            also: None,
        }
    }

    pub fn help(&self) -> &'static str {
        self.code.help()
    }
}

/// As a person reads it, on two to four lines.
impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "error[{:?}] {}", self.code, printable(&self.message))?;
        if let Some(at) = &self.at {
            write!(f, "\n{}", at.pointer())?;
        }
        if let Some((what, at)) = &self.also {
            write!(f, "\n  {} at {at}", printable(what))?;
        }
        write!(f, "\n  help: {}", self.help())
    }
}

/// `s` on one line with its control characters as escapes: text from a file or from the network
/// moves no cursor and forges no line.
pub fn printable(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        // The two marks that turn the direction of a line are no control characters to Rust.
        let turns = matches!(c, '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}');
        if c != '\t' && (c.is_control() || turns) {
            let _ = write!(out, "\\u{{{:x}}}", u32::from(c));
        } else {
            out.push(c);
        }
    }
    out
}
