//! What a person types: an answer, or a value that the terminal does not show.

use crate::fail::Fail;
use rustix::termios::{
    LocalModes, OptionalActions, SpecialCodeIndex, Termios, tcgetattr, tcsetattr,
};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};

fn terminal(why: &str) -> Result<File, Fail> {
    let open = File::options().read(true).write(true).open("/dev/tty");
    open.map_err(|_| Fail::usage(why))
}

fn broken(e: impl std::fmt::Display) -> Fail {
    Fail::usage(format!("the terminal: {e}"))
}

/// Puts the terminal back as it was, however reading ended.
struct Restored<'a>(&'a File, Termios);

impl Drop for Restored<'_> {
    fn drop(&mut self) {
        let _ = tcsetattr(self.0, OptionalActions::Now, &self.1);
    }
}

/// Reads the value of `field`. The keys come one by one, so that Ctrl-C is a key too: it ends the
/// command only once the terminal is as it was.
pub fn hidden(field: &str) -> Result<String, Fail> {
    let mut tty = terminal(
        "there is no terminal to type a value at: give FIELD=@FILE, or FIELD=- for the input",
    )?;
    let was = tcgetattr(&tty).map_err(broken)?;
    let mut quiet = was.clone();
    quiet.local_modes -= LocalModes::ECHO | LocalModes::ICANON | LocalModes::ISIG;
    quiet.special_codes[SpecialCodeIndex::VMIN] = 1;
    quiet.special_codes[SpecialCodeIndex::VTIME] = 0;
    let restored = Restored(&tty, was);
    tcsetattr(&tty, OptionalActions::Flush, &quiet).map_err(broken)?;
    let shown = ng_author::printable(field);
    write!(&tty, "value of {shown}, not shown: ").map_err(broken)?;
    let typed = keys(BufReader::new(&tty).bytes());
    drop(restored);
    writeln!(tty).map_err(broken)?;
    let typed = typed.map_err(broken)?;
    let typed = typed.ok_or_else(|| Fail::usage("ended: nothing was sent"))?;
    String::from_utf8(typed).map_err(|_| Fail::usage("what was typed is not text in UTF-8"))
}

/// What was typed up to Enter. None: it was given up.
fn keys(from: impl Iterator<Item = std::io::Result<u8>>) -> std::io::Result<Option<Vec<u8>>> {
    let mut typed: Vec<u8> = Vec::new();
    for key in from {
        match key? {
            b'\n' | b'\r' => return Ok(Some(typed)),
            // Ctrl-C and Ctrl-D.
            3 | 4 => return Ok(None),
            // Ctrl-U.
            21 => typed.clear(),
            // Backspace takes a whole character.
            8 | 127 => while typed.pop().is_some_and(|b| b & 0xc0 == 0x80) {},
            other => typed.push(other),
        }
    }
    Ok(None)
}

/// Asks for a `yes`.
pub fn agreed(question: &str) -> Result<bool, Fail> {
    let mut tty =
        terminal("there is no terminal to ask at: look with --plan, and then give --yes")?;
    write!(tty, "{question} Type yes: ").map_err(broken)?;
    let mut answer = String::new();
    BufReader::new(tty).read_line(&mut answer).map_err(broken)?;
    Ok(answer.trim() == "yes")
}

#[cfg(test)]
mod tests {
    use super::keys;

    #[test]
    fn keys_make_a_value() {
        let typed = |s: &str| keys(s.bytes().map(Ok)).expect("read");
        assert_eq!(
            typed("wrong\x15pa\u{e9}\x7fss\rmore"),
            Some(b"pass".to_vec())
        );
        assert_eq!(typed("\x7f\n"), Some(Vec::new()));
        assert_eq!(typed("pa\x03ss\n"), None);
        assert_eq!(typed("cut"), None);
    }
}
