//! What a type is on the wire, written out for a version's description.
//!
//! [`wire!`](crate::wire!) makes a message type: the type as written, strict JSON both ways, and its
//! line-by-line definition. Names in the JSON are the Rust names, as in `ng-model`, so the
//! definition cannot say another name than the one that is sent.

use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::num::{NonZeroU16, NonZeroU32};

/// A type that may be part of a message.
pub trait Wire {
    /// How a field of this type is written in a definition.
    fn name() -> String;
    /// Adds the definition of this type, and of every type in it.
    fn define(into: &mut Definitions);
}

/// Definitions by name, so a description has one order whatever the source's is.
#[derive(Default)]
pub struct Definitions(BTreeMap<String, String>);

impl Definitions {
    /// Whether this type has no definition yet. It is then the caller's to write: the name is
    /// taken now, so a type that holds itself ends.
    pub fn begin(&mut self, name: &str) -> bool {
        let new = !self.0.contains_key(name);
        if new {
            self.0.insert(name.to_owned(), String::new());
        }
        new
    }

    pub fn write(&mut self, name: &str, text: String) {
        self.0.insert(name.to_owned(), text);
    }

    pub fn text(&self) -> String {
        self.0.iter().map(|(name, text)| format!("{name} {text}\n")).collect()
    }
}

macro_rules! plain {
    ($($t:ty => $name:literal),* $(,)?) => {$(
        impl Wire for $t {
            fn name() -> String {
                $name.to_owned()
            }
            fn define(_: &mut Definitions) {}
        }
    )*};
}

plain! {
    bool => "bool",
    u8 => "u8",
    u16 => "u16",
    u32 => "u32",
    u64 => "u64",
    i32 => "i32",
    i64 => "i64",
    NonZeroU16 => "u16 from 1",
    NonZeroU32 => "u32 from 1",
    String => "text",
    IpAddr => "IP address",
    SocketAddr => "IP address and port",
    Ipv4Addr => "IPv4 address",
    Ipv6Addr => "IPv6 address",
    ng_model::Id => "16 bytes in hex",
    ng_model::Hash => "32 bytes in hex",
    ng_model::Gen => "u32",
}

impl<T: Wire> Wire for Vec<T> {
    fn name() -> String {
        format!("[{}]", T::name())
    }
    fn define(into: &mut Definitions) {
        T::define(into);
    }
}

impl<T: Wire> Wire for Option<T> {
    fn name() -> String {
        format!("{} or null", T::name())
    }
    fn define(into: &mut Definitions) {
        T::define(into);
    }
}

/// Makes one message type, a struct or an enum, from its plain Rust form.
#[macro_export]
macro_rules! wire {
    ($(#[$m:meta])* pub struct $name:ident(pub $t:ty);) => {
        $(#[$m])*
        #[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
        pub struct $name(pub $t);

        impl $crate::wire::Wire for $name {
            fn name() -> String {
                stringify!($name).to_owned()
            }
            fn define(into: &mut $crate::wire::Definitions) {
                if into.begin(stringify!($name)) {
                    <$t as $crate::wire::Wire>::define(into);
                    into.write(stringify!($name), format!("= {}\n", <$t as $crate::wire::Wire>::name()));
                }
            }
        }
    };
    ($(#[$m:meta])* pub struct $name:ident {
        $($(#[$fm:meta])* pub $f:ident: $t:ty),* $(,)?
    }) => {
        $(#[$m])*
        #[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        pub struct $name { $($(#[$fm])* pub $f: $t),* }

        impl $crate::wire::Wire for $name {
            fn name() -> String {
                stringify!($name).to_owned()
            }
            fn define(into: &mut $crate::wire::Definitions) {
                if into.begin(stringify!($name)) {
                    let mut s = String::from("{\n");
                    $(
                        s.push_str(&format!("  {}: {}\n", stringify!($f), <$t as $crate::wire::Wire>::name()));
                        <$t as $crate::wire::Wire>::define(into);
                    )*
                    into.write(stringify!($name), s + "}\n");
                }
            }
        }
    };
    ($(#[$m:meta])* pub enum $name:ident {
        $($(#[$vm:meta])* $v:ident $(($vt:ty))? $({ $($(#[$fm:meta])* $f:ident: $ft:ty),* $(,)? })?),* $(,)?
    }) => {
        $(#[$m])*
        #[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        pub enum $name { $($(#[$vm])* $v $(($vt))? $({ $($(#[$fm])* $f: $ft),* })?),* }

        impl $crate::wire::Wire for $name {
            fn name() -> String {
                stringify!($name).to_owned()
            }
            fn define(into: &mut $crate::wire::Definitions) {
                if into.begin(stringify!($name)) {
                    let mut s = String::from("one of\n");
                    $(
                        s.push_str(concat!("  ", stringify!($v)));
                        $(
                            s.push_str(&format!(" {}", <$vt as $crate::wire::Wire>::name()));
                            <$vt as $crate::wire::Wire>::define(into);
                        )?
                        $($(
                            s.push_str(&format!("\n    {}: {}", stringify!($f), <$ft as $crate::wire::Wire>::name()));
                            <$ft as $crate::wire::Wire>::define(into);
                        )*)?
                        s.push('\n');
                    )*
                    into.write(stringify!($name), s);
                }
            }
        }
    };
}
