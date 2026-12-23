//! Prints every route, a line each: its method and its path. For a script that asks them all
//! (scripts/views.sh).
#![forbid(unsafe_code)]

fn main() {
    let not_built = ng_api::NOT_BUILT.iter().map(|(method, path, _)| (method.as_str().to_owned(), *path));
    for (method, path) in ng_api::ROUTES.iter().map(|(method, path)| (method.to_uppercase(), *path)).chain(not_built) {
        println!("{method} {path}");
    }
}
