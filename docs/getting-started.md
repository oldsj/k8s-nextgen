# Getting started

One machine, one cluster, one page served by it, and the page back after a reboot. Read it top to bottom and run each command as it is written.

> **This is release 10, the rough path. What is not here yet:**
>
> - **No route, so no name.** The page is reached at its instance's own address, from the machine itself. Nothing on the network can reach it.
> - **Nobody is refused.** Install declares a gateway, but no route through it is built yet, so nothing stands in front of the page to refuse a request.
> - **Nobody signs in.** There is no sign-in yet, built in or from an outside provider.
>
> Each of these is planned in `experiments/first-build/plans/first-fifteen-minutes.md`. The commands below were copied from measured runs on releases 8 and 10 (see "Measured runs" at the foot). The first build is a prototype that tests a design; do not put anything on it that you need to keep.

## What you need

- One machine running Ubuntu 24.04 on amd64, with 2 CPUs, 2 GiB of memory and 20 GiB of disk. Nothing of this project needs to be on it.
- A user on it who can run `sudo`.
- The bundle, `nextgen-10-linux-amd64.tar.gz`, in that user's home folder. Copy it there with `scp` or any other way. It holds the program, its install script, its systemd units and gVisor's `runsc`, the sandbox the page runs in.
- The network, during the install and the first start of the page: install fetches packages from Ubuntu's archive, and the page's image comes from Docker Hub.

What you do not need: a domain, an account anywhere, a DNS credential, or a checkout of the source.

All the commands below run on the machine, in your home folder, except one wait in step 6.

## 1. Make the cluster

Unpack the bundle and run its install as root:

```sh
tar -xzf nextgen-10-linux-amd64.tar.gz
sudo ./nextgen/install
```

It takes about twenty seconds, most of them the packages. What it prints, in order:

- `the bundle's sums check`: no file of the bundle was changed. If one was, install names it and stops before it changes anything.
- One `met` line for each thing the machine must have: Ubuntu 24.04, cgroup v2, IPv6, free memory and disk, and the machine's address with ports 443 and 80 free on it. A `missing` line names what is missing, with a `fix:` line under it; install lists every one, then stops having changed nothing. Fix them and run it again.
- `from Ubuntu's archive: skopeo umoci ...`, then `added skopeo umoci, and what they need: ...`. Skopeo pulls images and umoci unpacks them; the packages they need are named on the same line. Apt's own output is not shown. Install records what it added, so that `remove --purge` can take it away.
- `runsc ... copied from the bundle into /usr/local/bin`.
- Two indented lines from the units' install: `made /etc/nextgen/tokens; the owner's token is in /etc/nextgen/owner.token`, the one token that may change everything on this cluster, in a file only root can read; and `installed and started`, with the four systemd units: the server, the node's agent, the gateway, and a drain that stops the page cleanly when the machine shuts down.
- `node node-1 is enrolled`: the agent on this machine has joined the cluster.
- The first-run changeset and its plan: `+ gateway home (new)` at the machine's address, and `+ tenant home (new)`, whose routes will go through that gateway. Then `committed at index ...`.
- `done in`, with the minutes and the seconds of each part, and four lines: what it made, where the token is, the next command and how to take it all away.

## 2. Give the command-line tool its token

The tool reads the token from the variable `NEXTGEN_TOKEN`. Set it for this shell from the file install made:

```sh
export NEXTGEN_TOKEN=$(sudo cat /etc/nextgen/owner.token)
```

The token is now in this shell's environment until you close it. Treat it as a password.

Run with `sudo`, the tool would find the token and the server by itself, as install's last lines say. This page was measured giving them by hand: every command below names the server with `--server http://127.0.0.1:7600`, which is reached only from the machine. Every command also names the tenant, `--tenant root`: the cluster's own tenant, where the owner's token may write.

## 3. Host a page

A page is a workload: an image, the user it runs as (never root), the command it runs, and the port it serves. Save this as `page.ts`:

```sh
cat > page.ts <<'EOF'
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  user: "1000",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
EOF
```

Apply it:

```sh
nextgen apply -f page.ts --tenant root --server http://127.0.0.1:7600
```

It prints `committed at index ...`, the changeset and `insert workload page`. The declaration is stored; the node now pulls the image and starts the page in a gVisor sandbox. `apply` does not wait for that.

## 4. See that it runs

```sh
nextgen view workload page --tenant root --server http://127.0.0.1:7600
```

The second line is indented and begins with `ready`. When it reads `ready     ready`, followed by the report in brackets, the page is up; on a fresh machine this takes a few seconds, most of them the image's pull. If it says anything else, such as `not ready` and `pulling` while the image comes down, wait a few seconds and run the same command again. When something is wrong, the view says what, with a code and a fix (see "When it did not work").

## 5. Fetch the page

The page has no name yet, so read its instance's address:

```sh
nextgen view workload page --tenant root --server http://127.0.0.1:7600 --field address
```

It prints one IPv6 address. Put it in place of `ADDRESS` in the command below, and keep the brackets in the command, `[` and `]`, around it:

```sh
curl -s "http://[ADDRESS]:8080/"
```

It prints `hello`, which the page's command wrote.

## 6. Reboot, and fetch it again

```sh
sudo reboot
```

It may print nothing, or the connection to the machine may close; either way the machine restarts. On your own computer, wait half a minute for it to start again:

```sh
sleep 30
```

Then, on the machine, fetch the page with the same command as in step 5. Nothing else needs to run first:

```sh
curl -s "http://[ADDRESS]:8080/"
```

It prints `hello`. The server, the agent and the page came back by themselves, at the same address. This is the last step.

<!-- end of the path: the measurement scores the commands above this line -->
<!-- placeholders: ADDRESS -->

## When it did not work

`nextgen view workload page --tenant root --server http://127.0.0.1:7600` says why a page is not ready, in one line that begins with a code, followed by the facts and a fix. The five a first page meets:

| Code | What it means |
|---|---|
| R0101 | The image cannot be pulled: a wrong name, or no network to the registry |
| R0102 | The process exits as it starts, before it was ever ready. The view shows its last lines of output |
| R0105 | The process runs, and nothing accepts connections on the declared port |
| R0110 | The port accepts connections on IPv4 only. A server must listen on `[::]` |
| R0109 | The sandbox did not start. The view shows what the node said |

The instance's own output:

```sh
nextgen logs workload page --tenant root --server http://127.0.0.1:7600
```

If install stopped at a `missing` line, do what its `fix:` line says and run `sudo ./nextgen/install` again.

## Taking it away

```sh
sudo ./nextgen/install remove --purge
```

It asks for the cluster's name, `home`, typed back: the secrets root key goes with the store, and every backup of the store becomes unreadable. Then it stops the page and removes the units, the program, the store, `/etc/nextgen` with the token and the key, the gateway's system user, `runsc`, and the packages install added. It leaves nothing else that install added.

Without `--purge`, `sudo ./nextgen/install remove` stops the page and removes the units and the program, and keeps the store, the settings, the token, the key, `runsc` and the packages: `sudo ./nextgen/install` then serves what was declared again.

## Next

- A larger page: `experiments/first-build/examples/home4` is a real web server with its configuration declared as files.
- What a route, a name, a refusal and a sign-in will look like on the first day: `experiments/first-build/plans/first-fifteen-minutes.md`.

## Measured runs

Each row is one run of `experiments/first-build/scripts/first/measure.sh` on a fresh machine. Steps are the commands typed; files, those that made or changed a file; copied, values copied by hand from one command's output into another; retries, a command run again; guesses, a command the page did not give, or a stop. Times are minutes and seconds: the commands' own time plus the copy of the bundle, with install, the pull and the reboot as parts of it (the reboot includes the half minute step 6 asks for). Thinking is the time between commands, beside the total.

| Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 | 46bfec0cab79 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 1:03 | 0:29 | 0:01 | 0:31 | 0:20 |
| 8 | 46bfec0cab79 | a fresh agent | 11 | 1 | 2 | 0 | 0 | 1:04 | 0:29 | 0:01 | 0:31 | 0:18 |
| 10 | 964d386a2e58 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 0:58 | 0:20 | 0:02 | 0:31 | 0:23 |
