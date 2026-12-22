//! Prints version 1's description: `cargo run -p ng-nodeproto --example describe >pins/node-1.txt`.
fn main() {
    print!("{}", ng_nodeproto::v1::description());
}
