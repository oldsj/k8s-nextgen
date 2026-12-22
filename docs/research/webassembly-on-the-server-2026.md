# WebAssembly on the server, as read in December 2026

Compiled on 2026-12-14. Sourcing: both links were opened on that date and the claims below were checked against their text. Quotes are short, word for word. Statements marked "Inference" are this file's reading, not something a source says. This note is reference only. It decides nothing.

The author shared the two links below on 14 December 2026, with a line by Solomon Hykes, Docker's founder, as the author quoted it (the post quotes its first sentence, from 2019): "If WASM+WASI existed in 2008, we wouldn't have needed to create Docker. That's how important it is. WebAssembly on the server is the future of computing."

## 1. The post

Sarah Drasner, [Recalculating how we use WebAssembly](https://sarah.dev/blog/recalculating-how-we-use-webassembly/), 12 December 2026.

- **Why look again.** No failure prompted it. Writing code for WebAssembly costs less now that AI writes much of it ("the authoring tax just dropped sharply"). There is "a massive new need for fast, portable sandboxes", for untrusted and agent-written code. The specifications have moved: Wasm 3.0 adds garbage collection, 64-bit memory and exceptions, and WASI 0.3 brings native async to the Component Model.
- **Start time.** A module "can be instantiated in well under a millisecond". Fermyon and Akamai report cold starts of about half a millisecond with Spin, against "hundreds of milliseconds" for containers. These figures are cited from others, not measured by the post.
- **Limits it names.** Linear memory does not stop a C or C++ overflow inside the module. Runtimes have bugs: it cites a 2023 Wasmtime and Cranelift CVE. Spectre side channels still matter in a shared process. "Sandboxed" does not mean "safe", and the post recommends WebAssembly with OS or microVM isolation around it.
- **Where it fits.** "Lightweight, portable, untrusted compute". Containers stay for software that needs a full OS or POSIX.
- **The Hykes line** is quoted as a sign of how much WebAssembly matters, not tested.

## 2. The discussion

[Hacker News, item 50891531](https://news.ycombinator.com/item?id=50891531), read about four hours after it was posted: 61 points and 35 comments.

- **The theme is sandboxing and capabilities**, not WebAssembly as a container or VM replacement. No comment takes up the Hykes line. No comment gives production figures.
- **For:** one commenter holds that a module with no clock and no I/O is safe from Spectre and Meltdown, and that "concentrating hardening on these shared low-level runtimes pays off".
- **Against:** "Not _all_ software should use WASM for this use-case"; agents are already finding holes in browser engines and their WebAssembly runtimes; "Production implementations are mostly not verified"; and debugging tools lag far behind native ones.
- **The interface is split.** A founder of Wasmer argues WASI is too narrow and backs WASIX. Another commenter answers that WASIX "forked off of WASI p1, is incompatible with WASI p3". The founder replies that "WASI p3 is actually incompatible with WASI p1, while WASIX is a superset of it".

## 3. Held against the design and the first build

- **The design gives WebAssembly two places.** A workload class for small functions with millisecond start ([design.md](../design.md), "WASM module"). Also the control plane's extensions, run as sandboxed modules under deterministic fuel ([design.md](../design.md), extensions). The first build writes its controllers in Go, a departure from the origin ([rewrite-lessons.md](../rewrite-lessons.md), "Controllers and what-if").
- **The home's services are not WebAssembly.** Every home service run on the first build on 13 December was an OCI image of existing Linux software: databases, media managers, home automation, a game server on the JVM ([plans/home-in-shadow.d](../../experiments/first-build/plans/home-in-shadow.d/)). The Sandbox class ran 26 of them on one test machine of 8 GiB, with each sandbox's runsc process about 13 MiB.
- **Inference:** the Hykes line describes software written for WebAssembly. It does not change what a home of existing images needs, which is a sandbox for Linux processes.
- **Inference:** the post's lane, untrusted and short-lived compute, is the design's extension tier. Agent-written tool code is an example of it.
- **Inference:** Wasmtime is a Rust library, so a rewrite in Rust can embed it for extensions with fuel or epoch limits. A Go control plane could not do that as directly.
- **Inference:** the split between WASI p1, p3 and WASIX means a host that picks one interface bets on it. The post's own advice is a sandbox inside OS or microVM isolation, which matches the design's layering.

## 4. Not verified

- The CVE, the USENIX paper and the Fermyon figures the post cites were not opened.
- Whether WASI 0.3 has shipped in a stable Wasmtime release was not checked.
- No WebAssembly runtime was run or measured for this note.
