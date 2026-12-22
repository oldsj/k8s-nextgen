# Getting started

One machine, one cluster, one private page served by it at a name over HTTPS, a stranger refused, you signed in, and the page back after a reboot. Read it top to bottom and run each command as it is written.

> **This page describes the Go build, which is frozen.** The platform in Rust has nothing to install yet; this page is rewritten when it does.

> **This is release 12. What is not here yet:**
>
> - **The path uses no browser.** Every request below is made with `curl` on the machine itself, standing in for a browser. A real browser on a second machine has signed in through the same kind of gateway and sign-in host once, for an application and not for this page: see "In a browser".
> - **The name is in no DNS.** Each `curl` below is told where the name is by a file of its options, saved in step 3. A device with a browser needs a line in its hosts file.
> - **No passkeys.** You sign a browser in by typing the code it shows into the command line.
>
> The rows of "Measured runs" at the foot are of release 10's page, walked through the measurement on fresh machines. Release 12's path has not been walked through it. Its commands are release 10's but for the bundle's name, and with release 12 the install has run on real test machines, and steps 1 to 3 have been run by `experiments/first-build/scripts/second-node.sh`. `experiments/first-build/scripts/first-join.sh` runs the same path, the second person included, with its own commands. The first build is a prototype that tests a design; do not put anything on it that you need to keep.

## What you need

- One machine running Ubuntu 24.04 on amd64, with 2 CPUs, 2 GiB of memory and 20 GiB of disk. Nothing of this project needs to be on it.
- A user on it who can run `sudo`.
- The bundle, `nextgen-13-linux-amd64.tar.gz`, in that user's home folder. Copy it there with `scp` or any other way. It holds the program, its install script, its systemd units and gVisor's `runsc`, the sandbox the page runs in, and the declaration of [the next page's](an-application.md) application, in `nextgen/examples/tasks`.
- The network, during the install and the first start of the page: install fetches packages from Ubuntu's archive, and the page's image comes from Docker Hub.

What you do not need: a domain, an account anywhere, a DNS credential, an identity provider, or a checkout of the source.

All the commands below run on the machine, in your home folder, except one wait in step 6. Type each as it is written: each works the same with a terminal and without one, as in a script or under an agent.

## 1. Make the cluster

Unpack the bundle and run its install as root:

```sh
tar -xzf nextgen-13-linux-amd64.tar.gz
sudo ./nextgen/install
```

It takes about twenty seconds, most of them the packages. What it prints, in order:

- `the bundle's sums check`: no file of the bundle was changed. If one was, install names it and stops before it changes anything.
- One `met` line for each thing the machine must have: Ubuntu 24.04, cgroup v2, IPv6, free memory and disk, and the machine's address with ports 443 and 80 free on it. A `missing` line names what is missing, with a `fix:` line under it; install lists every one, then stops having changed nothing. Fix them and run it again.
- `from Ubuntu's archive: skopeo umoci ...`, then `added skopeo umoci, and what they need: ...`. Skopeo pulls images and umoci unpacks them. Apt's own output is not shown. Install records what it added, so that `remove --purge` can take it away.
- `runsc ... copied from the bundle into /usr/local/bin`.
- Three indented lines from the units' install: `restic is not installed`, which matters only for backing up volumes and not for this page; `made /etc/nextgen/tokens; the owner's token is in /etc/nextgen/owner.token`, the one token that may change everything on this cluster, in a file only root can read; and `installed and started`, with the four systemd units: the server, the node's agent, the gateway, and a drain that stops the page cleanly when the machine shuts down.
- `node node-1 is enrolled`: the agent on this machine has joined the cluster.
- The first-run changeset and its plan, three objects, then `committed at index ...`:
  - `+ domain home (new)`: the cluster's own domain, `home.internal`. Its certificates come from the cluster itself, with no outside call. Its plan says the limits: a certificate under it is trusted only where you have installed the cluster's root, the root vouches for names under `home.internal` and for nothing else, and no DNS holds any name under it.
  - `+ gateway home (new)`: the gateway at the machine's address, on ports 443 and 80, with its sign-in host `sign-in.home.internal`, where a browser that is not signed in is shown a code.
  - `+ tenant home (new)`, whose routes go through that gateway.
- `done in`, with the minutes and the seconds of each part, and five lines: what it made, with the machine's address after `gateway home at`; where the token is; the next command; and how to take it all away.

From here, `sudo nextgen` finds the server and the owner's token by itself, and acts in the tenant `home` when no tenant is named. No token is typed, and none goes into your shell.

## 2. Host a page

A page is two objects: a workload (an image, the user it runs as, never root, the command it runs, and the port it serves) and a route (the name it is served at). Save this as `page.ts`:

```sh
cat > page.ts <<'EOF'
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  user: "1000",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
export const front = route("page", { host: "page.home.internal", to: page, port: 8080, certificate: "cluster" });
EOF
```

The route names no gateway, no domain and no one who may see it. It goes through the gateway install declared, under the cluster's own domain. `certificate: "cluster"` says you know a browser warns until the cluster's root is trusted. With no `who`, the page is for the cluster's members only, and with no `where`, it is private.

Apply it, and wait for the page to come up:

```sh
sudo nextgen apply -f page.ts --wait
```

`--wait` says to wait. In a terminal apply waits without it; where its output is not a terminal, apply without it prints no plan and returns at the commit.

It prints the plan first, for `root/home`: `+ workload page (new)` and `+ route page (new)`. Under the route:

- `served: https://page.home.internal on ADDRESS port 443 (private)`, with the machine's address for `ADDRESS`, and the certificate's limits.
- `no DNS holds page.home.internal`, then the line that saves the root, and the `curl` line, which tells curl that the page's name and the sign-in host's are at the machine's address. Step 3 saves the root and these options in two files, and steps 4 to 6 use them.
- `a page load is sent to the sign-in host sign-in.home.internal, which shows a code, ...`: what step 5 does, and what step 5 adds to the `curl` line.
- `in a browser on another device, ... its hosts file holds this line:`, then the line, with the machine's address and both names, then where the device fetches the root from the gateway and the root's fingerprint. See "In a browser".
- `who: members: ...; today 1: owner`: you are the one member. Its limits: everyone who can sign in today is a member of every route.
- `sign-in: at https://sign-in.home.internal ...`: how a browser is signed in, and that a sign-in lasts 12 hours.

Then `committed at index ...`, and a line `waiting for ...` that says how long it waits: up to three minutes for the image and the start, then up to the workload's `ready_within` and a settle time. Then one line each time where the page stands changes: `no instance placed yet`, then the instance, its node and its generation with `pulling`, `running, not ready` and `running, ready`. It ends with `converged: workload page rev 1.1: ready for ...`, the route's lines again, and `converged: every outcome of changeset ...`. On a fresh machine this takes about half a minute, most of it the image's pull. If the page does not come up, apply ends with a code instead, and says why (see "When it did not work").

## 3. Save the cluster's root, and where its names are

One command, which writes two files:

```sh
sudo nextgen authority root > root.pem && cat > page.curl <<EOF
cacert = root.pem
resolve = page.home.internal:443:$(sudo nextgen get gateway home --tenant root --field address)
resolve = sign-in.home.internal:443:$(sudo nextgen get gateway home --tenant root --field address)
EOF
```

`root.pem` is the root certificate that vouches for names under `home.internal`. The command prints one line about it: `the cluster's route authority root, for names under home.internal only, sha256:..., valid until 2046-12-01`.

`page.curl` holds the options of the `curl` line apply printed, one to a line, as curl reads them with `-K page.curl`: check the certificate against `root.pem`, and find both names at the machine's address. `sudo nextgen get` reads that address from the gateway install declared, the one install printed after `gateway home at`, and the shell puts it in, so you copy nothing. The files stay in your home folder, and a reboot keeps them. The command was walked on a machine with an IPv4 address only: where install chose an IPv6 address, curl needs it in square brackets in `page.curl`, as in the line apply printed.

Each `curl` below checks the page's certificate against the root in full. Nothing is skipped and there is no `-k`.

## 4. See that a stranger is refused

This is the `curl` line apply printed, with its options read from `page.curl`:

```sh
curl -K page.curl https://page.home.internal/
```

It prints `sign-in required: open https://page.home.internal/ in a browser, and admit the code that sign-in.home.internal shows`. The gateway answered 401, and the page never saw the request: a request that is not a page load, from a script or a program, is refused and never sent anywhere else.

## 5. Sign in

Now ask as a browser does, with what the plan says to add to the `curl` line: a page load (`Accept: text/html`), keeping cookies in a file, following where the gateway sends it:

```sh
curl -s -K page.curl -H 'Accept: text/html' -b cookies.txt -c cookies.txt -L https://page.home.internal/
```

It prints a short HTML page from `sign-in.home.internal`, titled `Sign in to page.home.internal`. In it is this browser's code, eight letters and digits, in a line `nextgen sign-in admit CODE`. The code belongs to the cookie in `cookies.txt`: in any other browser it opens nothing, and it lasts five minutes.

Admit it, with the code in place of `CODE`:

```sh
sudo nextgen sign-in admit CODE --yes
```

It says who is being signed in, until when and on which gateway, `admit the browser that shows this code as owner, until ..., on gateway home`, and admits it. `--yes` says not to ask: without it, admit asks `admit? [y/N]` first and admits only on `y`. It prints `admitted: sign-in si-... for owner, until ...; 1 live`, and the command that ends it sooner.

Now the same command as before:

```sh
curl -s -K page.curl -H 'Accept: text/html' -b cookies.txt -c cookies.txt -L https://page.home.internal/
```

It prints `hello`, which the page's command wrote. The gateway sent the request to the sign-in host, which saw the code was admitted and sent it back with a ticket, and the gateway set the sign-in's cookie. From now on `cookies.txt` opens the page straight away, for 12 hours.

## 6. Reboot, and fetch it again

```sh
sudo reboot
```

It may print nothing, or the connection to the machine may close; either way the machine restarts. On your own computer, wait half a minute for it to start again:

```sh
sleep 30
```

Then, on the machine, fetch the page with your cookie file. Nothing else needs to run first:

```sh
curl -s -K page.curl -H 'Accept: text/html' -b cookies.txt -c cookies.txt -L https://page.home.internal/
```

It prints `hello`. The server, the agent, the gateway, its certificate, your sign-in and the page came back by themselves, at the same address. This is the last step. The section after it is optional.

<!-- end of the path: the measurement scores the commands above this line -->
<!-- placeholders: CODE -->

## Optional: a second person, and taking them away

This is not part of the path above, and the measurement does not count it. It shows that a member's sign-in ends with their token. It needs the cluster from the path, rebooted or not.

Give a second person a token of their own, in a credential file only they can read. It can read the cluster and change nothing, and it makes them a member:

```sh
sudo nextgen token add --file /etc/nextgen/tokens --person second --role reader --out second.cred
```

It prints `token for second, ... roles [reader], expires ...: written to second.cred (mode 0600, given to uid 1000, who ran sudo)`. The token is in that file only.

Their browser, with its own cookie file:

```sh
curl -s -K page.curl -H 'Accept: text/html' -b second.txt -c second.txt -L https://page.home.internal/
```

It shows another code. They admit it with their own credential, not yours, with the code in place of `CODE`:

```sh
NEXTGEN_CREDENTIAL=second.cred nextgen sign-in admit CODE --yes
```

It says `as second`. The server takes a new token a moment after `token add`: an admit run straight after it can be refused with `A0101`, and works when run again. The same `curl` with `second.txt` now prints `hello`:

```sh
curl -s -K page.curl -H 'Accept: text/html' -b second.txt -c second.txt -L https://page.home.internal/
```

Take their token away:

```sh
sudo nextgen token remove --file /etc/nextgen/tokens --person second
```

It prints `removed 1 token(s) for second`. Within a second their sign-in is no longer sent to the gateway. A second later, their cookie file opens nothing:

```sh
sleep 1 && curl -K page.curl -b second.txt https://page.home.internal/
```

It prints `sign-in required: ...`, as for a stranger. Yours still opens the page:

```sh
curl -s -K page.curl -H 'Accept: text/html' -b cookies.txt -c cookies.txt -L https://page.home.internal/
```

It prints `hello`.

## Optional: a second machine

This is not part of the path above, and the measurement does not count it. Read its limits first: a second machine is room for workloads, and today it is fit for few.

- Both machines need the same bundle, of release 11 or later. Release 10's bundle has no `install node`. With release 11's bundle nothing between the machines is wired. Release 12's build wires a path between them, as below.
- The second machine runs Ubuntu 24.04 on the cluster's architecture, and must reach the first machine directly, on TCP port 7643. With release 12, each machine must also reach the other on UDP port 51820.
- It is not a copy of the cluster. The control plane, the store and the gateway stay on the first machine: when it stops, nothing answers, with one node or with two.

On the first machine, in the folder that holds the bundle:

```sh
sudo ./nextgen/install node node-2
```

It moves the control plane's TLS port from loopback to the machine's address, with one restart of the server; this machine's agent reconnects, and its instances keep running. It writes `node-2.cred`, mode 0600, given to you, and prints no token. The file enrols one machine as `node-2`, once, within an hour; after that it opens nothing without that machine's key. Run the command again for a new file. With release 12 it also installs the `wireguard-tools` package, and its summary says that each machine must reach the other on UDP port 51820 and that the path between them has no preshared key.

Copy `node-2.cred` and the bundle to the second machine, into one folder. There, unpack the bundle, naming the file you copied (here release 12's), and join:

```sh
tar -xzf nextgen-13-linux-amd64.tar.gz
sudo ./nextgen/install --join node-2.cred
```

Before it changes anything, it checks the file, the architecture, the enrol-by time and that port 7643 answers. Then it installs the agent and the drain unit, with release 12 the `wireguard-tools` package too, and nothing else: no server, no store, no gateway and no owner's token. Near its end it prints `made:  node node-2 of the cluster at ...`. On the first machine, `sudo nextgen node node-2` shows the node.

What it costs:

- From `install node` on, the whole API answers at the first machine's address on port 7643, not only the nodes' sessions. Any machine that reaches it can call it with a token, a person's token included. It speaks TLS 1.3 only.
- Placement knows no trust. A new workload with no volume goes to the node with the least declared memory placed on it, so it may land on the second machine, and its secrets go with it. Whoever holds the second machine can read what is placed there. So nothing with real secrets belongs on a cluster with a second machine yet.
- With release 11, nothing between the machines is wired. A workload placed on the second machine runs there, but it does not answer through the first machine's gateway, and a call to or from it across the machines is dropped, with no diagnosis. Such a machine is fit only for workloads with no route and no caller across.
- With release 12, the machines have a path between them: WireGuard, each node told only the other nodes and instances its own workloads need. A workload on the second machine answers through the first machine's gateway, and a call declared inside a tenant crosses by name; anything not declared is dropped at both ends. When a node cannot make the path, R0118 names the workload and the node to install, and `sudo nextgen node NAME` shows what that node published. This has run on two test machines, on one network where they reach each other directly, with one peer each. The path has no preshared key, so it is below the crypto baseline: whoever later breaks Curve25519 can read a recording of it. One independent check of its isolation found no defect: even with root on the second machine, the first was reached only at what the second machine's own workloads declare calls and routes to. Whoever holds the second machine can still read everything placed there, so the point about trust above stands.
- When a machine goes silent, its workloads stay where they are, and R0117 on each names the node, since when and why it stays, until it returns. That is `cut_off: stay`, the default, and a workload that says nothing gets it; its plan shows only the field and `(default)`. With release 12, a workload with no volume that declares `cut_off: replace-now` is started on the other machine once the silent one's session expires, about 30 s; on two test machines a page answered again from the first 33 s after the second was switched off. What it trades: a machine that is cut off but still running keeps its copy until it reaches the first machine again, so for that time two copies run. So declare it only for a workload that does no harm when it runs twice. Plan refuses it on a workload with a volume.
- With release 12, when only the path's UDP port between the machines is blocked, every call across fails while `sudo nextgen node node-2` still reads the path ready and no diagnosis opens. Only each machine's agent log says so, 35 s to about three minutes after the block begins; in one run on two test machines the line came 82 s and 86 s after the block began, and the line that says the path is back within 2 s of its end.

To take it away, on the second machine, in the folder where you unpacked the bundle:

```sh
sudo ./nextgen/install remove
```

Then on the first:

```sh
sudo nextgen token remove --file /etc/nextgen/tokens --node node-2
sudo nextgen node remove node-2
```

`experiments/first-build/scripts/second-join.sh` and `second-node.sh` run these commands, with their own checks, on two fresh machines. `second-node.sh` also walked this section with release 12, by script, not by a fresh reader: six steps and, at its first run, two guesses, the commands to unpack the bundle and to remove the install on the second machine, which the section did not then give; with both on the page, a second run counted none. No fresh reader has walked it, and the measurement does not count it.

## When it did not work

`sudo nextgen apply -f page.ts --wait` waits for the page and, when it does not come up, ends with one line that begins with a code, the facts and a fix, the last lines the page printed, and the commands that show more. It exits 5 then, and 6 when it stopped waiting before the page was decided (a pull still running). One diagnosis does not end the wait at once: R0102, a process that exits before it was ever ready. The node starts it again after a backoff, and apply prints one line for each exit and waits until the workload's `ready_within`, counted from its first start; when a later start is ready it ends `converged`, exit 0, with a line saying how many starts it took, and when R0102 is still open after that time it ends 5. Every other diagnosis ends the wait at once. This has been shown against a stand-in node only. `sudo nextgen view workload page --tenant root/home` says where it stands now. The codes a first page meets:

| Code | What it means |
|---|---|
| R0101 | The image cannot be pulled: a wrong name, or no network to the registry |
| R0102 | The process exits as it starts, before it was ever ready. Apply shows its last lines of output |
| R0105 | The process runs, and nothing accepts connections on the declared port |
| R0110 | The port accepts connections on IPv4 only. A server must listen on `[::]` |
| R0109 | The sandbox did not start, with what the node said. On a first page it is most often an image that declares no user: the node refuses to run it as root, and says so. Give the workload a `user`, as `page.ts` does |

Plan refuses a route it cannot serve before anything is written, with the fix, and apply exits 2. Two a first route meets: R0216, a route under `home.internal` that does not say `certificate: "cluster"`; and R0215, `certificate: "cluster"` on a name outside `home.internal`.

What the page itself printed:

```sh
sudo nextgen logs workload page --tenant root/home
```

It needs `--tenant`: `logs` and `view` do not take the tenant `home` by themselves, as `apply` and `get` do.

If install stopped at a `missing` line, do what its `fix:` line says and run `sudo ./nextgen/install` again.

## In a browser

A real browser has done this once, on one run, and not for this page: a headless Chromium on a second machine running Ubuntu, signed in to the application of [An application with data](an-application.md) at `tasks.home.internal`, through the same gateway and sign-in host as this page. On that run the root was copied to the device by hand. Since then the gateway serves the root to a device, as below; that fetch and its comparison have been shown on a laptop against a test gateway only, and not on a real machine or device. The device needs two things:

- **The names.** The device's hosts file holds the line the plan of the route prints, with the machine's address and both names, the page's and the sign-in host's, since the browser is sent to the sign-in host too. For this page, with the address that `sudo nextgen get gateway home --tenant root --field address` prints on the machine in place of `ADDRESS`:

  ```sh
  echo 'ADDRESS page.home.internal sign-in.home.internal' | sudo tee -a /etc/hosts >/dev/null
  ```

- **The root, compared before it is trusted.** The gateway serves it on port 80 at `/.nextgen/root.pem`, and the plan of the route prints that address and the root's fingerprint. On the device, with the same address:

  ```sh
  curl -o root.pem http://ADDRESS/.nextgen/root.pem
  openssl x509 -in root.pem -outform der | sha256sum
  ```

  The hex it prints must be the one after `sha256:` in the line that `sudo nextgen authority root` prints on the machine, all 64 characters, as in step 3. The fetch is plain HTTP, so anyone on the way can hand the device another file. The fingerprint read on the machine, over a connection you already trust, is the only defence against that: a reader who skips the comparison trusts whatever the network gave them.

  Then trust it. Chromium on Linux trusts a root added to the user's own certificate store, `~/.pki/nssdb`, with `certutil` from the package `libnss3-tools`. On the test device this did it; the first command makes the certificate store only when there is none, since on a store that exists it asks for the store's password:

  ```sh
  sudo apt-get install -y libnss3-tools && mkdir -p ~/.pki/nssdb && { [ -f ~/.pki/nssdb/cert9.db ] || certutil -d sql:$HOME/.pki/nssdb -N --empty-password; } && certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n home.internal -i root.pem
  ```

What it did: it asked for the application by its name over HTTPS, with no certificate warning, was sent to the sign-in host and shown a code, and loaded that page again every five seconds. The code was admitted on the machine with `sudo nextgen sign-in admit CODE --yes`, and 4 s later the browser went on to the application by itself, with no command on the device. With the root taken out of the store again, the browser refused the sign-in host's certificate with `ERR_CERT_AUTHORITY_INVALID`.

Trusting the root lets the cluster vouch, in that browser, for any name under `home.internal`, so whoever controls the cluster can serve a page there that the browser shows with no warning. It hands over no other name: the same browser refused a certificate the root had signed for `outside.example.com`, with `ERR_CERT_INVALID`, and loaded one it signed for a name under `home.internal`. That is one browser on one run; no other browser, desktop system or phone has been tried.

## Taking it away

```sh
sudo ./nextgen/install remove --purge
```

It asks for the cluster's name, `home`, typed back: the secrets root key goes with the store, and every backup of the store becomes unreadable. Then it stops the page and removes the units, the program, the store, `/etc/nextgen` with the tokens and the key, the gateway's system user, `runsc`, and the packages install added. It leaves nothing else that install added. The files you made in your home folder (`page.ts`, `root.pem`, `page.curl`, the cookie files, `second.cred`) stay; remove them yourself.

Without `--purge`, `sudo ./nextgen/install remove` stops the page and removes the units and the program, and keeps the store, the settings, the tokens, the key, `runsc` and the packages: `sudo ./nextgen/install` then serves what was declared again.

## Next

- An application with data, a to-do list with its database, its backups and a way back to yesterday: [An application with data](an-application.md). It is a first draft, and says on each section what has run on a real machine.
- A larger page: `experiments/first-build/examples/home4` is a real web server with its configuration declared as files.
- A domain of your own, with its DNS method: the route's `host` moves under it and its `certificate` line goes. The plan of the first fifteen minutes says how: `experiments/first-build/plans/first-fifteen-minutes.md`.

## Measured runs

Each row is one run of `experiments/first-build/scripts/first/measure.sh` on a fresh machine. Every row is of release 8 or release 10; release 12's page has not been measured. Steps are the commands typed; files, those that made or changed a file; copied, values copied by hand from one command's output into another; retries, a command run again; guesses, a command the page did not give, or a stop. Times are minutes and seconds: the commands' own time plus the copy of the bundle, with install, the pull and the reboot as parts of it (the reboot includes the half minute step 6 asks for). Thinking is the time between commands, beside the total. The rows of release 8 and the first of release 10 are of the earlier page, which served the page with no route, no name and no sign-in. The fourth row is of the page with the route, the name and the sign-in, walked by its builder on the machine where `first-join.sh` had just run and removed everything: apt had kept the packages it fetched then, so its install is about eight seconds shorter than on a fresh machine (`first-join.sh` measured 18.8 s there). Through `./m` apply has no terminal, and in that row it returned at the commit, so the pull is from the commit to the start. From the sixth row on, apply is given `--wait` and ends after the instance has started, so the pull is below zero.

| Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 | 46bfec0cab79 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 1:03 | 0:29 | 0:01 | 0:31 | 0:20 |
| 8 | 46bfec0cab79 | a fresh agent | 11 | 1 | 2 | 0 | 0 | 1:04 | 0:29 | 0:01 | 0:31 | 0:18 |
| 10 | 964d386a2e58 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 0:58 | 0:20 | 0:02 | 0:31 | 0:23 |
| 10 | 382d8f2e0a20+changes | the builder, not a fresh agent | 19 | 2 | 8 | 0 | 0 | 0:48 | 0:08 | 0:01 | 0:31 | 0:28 |
| 10 | 093f92982b7a | a fresh agent | 9 | 2 | 2 | 0 | 2 | 0:32 | 0:21 | 0:01 | none | 0:16 |
| 10 | 6f498719416f | a fresh agent | 21 | 2 | 9 | 1 | 4 | 1:18 | 0:18 | 0:-16 | 0:31 | 0:37 |
| 10 | febb4ab63d36 | the builder, not a fresh agent | 12 | 2 | 0 | 0 | 0 | 1:24 | 0:26 | 0:-15 | 0:31 | 0:12 |
| 10 | ce57a0d6aaf0 | a fresh agent | 12 | 2 | 0 | 0 | 0 | 1:25 | 0:21 | 0:-16 | 0:32 | 0:15 |
| 10 | a79cbf951899 | the builder, not a fresh agent | 12 | 2 | 0 | 0 | 0 | 1:13 | 0:19 | 0:-15 | 0:31 | 0:17 |

The fifth and sixth rows are fresh agents given only the page as it then was, each on a machine made for the run, with no terminal. The first stopped at step 5: with no terminal, apply printed no plan and `sign-in admit` could not be answered, and the page did not yet say what to type there. The page was then changed, and the second reached the last step. In its row, three of the four guesses are the forms the page then gave for a reader with no terminal (`apply --wait`, and `--yes` twice), which the scoring counts because they were not in a command block; the fourth is a `cat` of the file it had written. Its one retry is the removed person's fetch, run less than a second after the removal. Its pull is negative because, with `--wait`, apply ends after the instance has started. Of its 21 steps, 12 reach the outcome (a private page, a stranger refused, the page back after a reboot), 8 are the second person, then a numbered step, and one is the `cat`. The machine's outbound connections during a run were not listed.

The page was then reshaped, with no change to the code: every command a reader types is in a command block, in the form that works with and without a terminal; the second person is an optional section after the path's end; and step 3 writes the root and curl's options into two files, so no fetch carries the address. The seventh row is this page, walked by its builder on a machine made for the run, with no terminal, every command as written. Its 12 steps are all on the page. Its 0 copied is the scoring's count, which looks for addresses and long values: the sign-in code, eight letters and digits, is still copied by hand from the fetch into `sign-in admit`, by design, since the person who admits a code is meant to read it from the browser they hold. Its install is eight seconds longer than the sixth row's, in the packages: 22.8 s of 26.1 s, from the mirror of the day. Its commit is the one the page was walked on; the page itself was not yet committed. A fresh agent has not walked this page.

The eighth row is the same page walked by a fresh agent given only the page, on a machine made for the run, with no terminal. It reached the last step with 12 steps, no retry and no guess, in 1:25: the target of twelve steps, no guesses and fifteen minutes is met. It typed every command as the page gives it and put in one value by hand, the sign-in code. It did not walk the optional section. Two things it noted, neither a stop: the stranger's fetch in step 4 also prints curl's progress meter, which the page does not mention; and the `curl` line that apply prints writes the root without `sudo`, where step 3 uses `sudo`.

The ninth row is the same page walked by its builder with every outbound connection the machine opened recorded, from before the first command to after the measurement's own reboot. The cluster's install and pull reached only Ubuntu's archive (`archive.ubuntu.com`) and Docker Hub (`registry-1.docker.io`, `auth.docker.io`, `production.cloudfront.docker.com`), besides the machine's own resolver and DHCP server; the operating system reached five services of its own, listed apart: `motd.ubuntu.com`, `contracts.canonical.com`, `livepatch.canonical.com` and `esm.ubuntu.com` while install's apt ran (only their timing suggests the distribution's apt hooks open them), and `api.snapcraft.io`, which snapd reaches at every boot. No other name was reached: no identity provider, and no DNS service but the machine's resolver.
