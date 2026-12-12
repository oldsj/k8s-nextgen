# Getting started

One machine, one cluster, one page served by it, and the page back after a reboot. Read it top to bottom and run each command as it is written.

> **This is release 8, the rough path. What is not here yet:**
>
> - **No route, so no name.** The page is reached at its instance's own address, from the machine itself. Nothing on the network can reach it.
> - **Nobody is refused.** No gateway stands in front of the page, so there is no request to refuse.
> - **Nobody signs in.** There is no sign-in yet, built in or from an outside provider.
>
> Each of these is planned in `experiments/first-build/plans/first-fifteen-minutes.md`. The commands below were copied from a measured run on release 8 (see "Measured runs" at the foot). The first build is a prototype that tests a design; do not put anything on it that you need to keep.

## What you need

- One machine running Ubuntu 24.04 on amd64, with 2 CPUs, 2 GiB of memory and 20 GiB of disk. Nothing of this project needs to be on it.
- A user on it who can run `sudo`.
- The bundle, `nextgen-8-linux-amd64.tar.gz`, in that user's home folder. Copy it there with `scp` or any other way. It holds the program, its install script and its systemd units.
- The network, during the install and the first start of the page: install fetches packages from Ubuntu's archive and gVisor's sandbox from Google's storage, and the page's image comes from Docker Hub.

What you do not need: a domain, an account anywhere, a DNS credential, or a checkout of the source.

All the commands below run on the machine, in your home folder, except one wait in step 6.

## 1. Make the cluster

Unpack the bundle and run its install as root:

```sh
tar -xzf nextgen-8-linux-amd64.tar.gz
sudo ./nextgen/install
```

It takes about half a minute. What it prints, in order:

- `the bundle's sums check`: no file of the bundle was changed.
- The packages it installs from Ubuntu's archive: `skopeo` and `umoci`, which pull and unpack images, and `bzip2`, with five packages they need. It installs only what is missing.
- `curl: (22) The requested URL returned error: 404`, then `gvisor.tar.bz2: OK`. The first line is expected: the gVisor release is published as one archive, and install asks for the older layout first.
- One `met` line for each thing the machine must have, such as cgroup v2, IPv6 and gVisor's `runsc`. A `missing` line stops the install and names what is missing.
- `the owner's token is in /etc/nextgen/owner.token`: the one token that may change everything on this cluster. Only root can read the file.
- `installed and started`, with the four systemd units: the server, the node's agent, the gateway, and a drain that stops the page cleanly when the machine shuts down.

## 2. Give the command-line tool its token

The tool reads the token from the variable `NEXTGEN_TOKEN`. Set it for this shell from the file install made:

```sh
export NEXTGEN_TOKEN=$(sudo cat /etc/nextgen/owner.token)
```

The token is now in this shell's environment until you close it. Treat it as a password.

The tool does not yet find the server by itself, so every command below names it with `--server http://127.0.0.1:7600`, which is reached only from the machine. Every command also names the tenant, `--tenant root`: the cluster's own tenant, where the owner's token may write.

## 3. Host a page

A page is a workload: an image, the command it runs, and the port it serves. Save this as `page.ts`:

```sh
cat > page.ts <<'EOF'
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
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

The second line begins `ready`. When it says `ready ready`, the page is up; on a fresh machine this takes a few seconds, most of them the image's pull. If it says anything else, such as `not ready` and `pulling` while the image comes down, wait a few seconds and run the same command again. When something is wrong, the view says what, with a code and a fix (see "When it did not work").

## 5. Fetch the page

The page has no name yet, so read its instance's address:

```sh
nextgen view workload page --tenant root --server http://127.0.0.1:7600 --field address
```

It prints one IPv6 address. Put it in place of `ADDRESS`, keeping the brackets:

```sh
curl "http://[ADDRESS]:8080/"
```

It prints `hello`, which the page's command wrote.

## 6. Reboot, and fetch it again

```sh
sudo reboot
```

The connection to the machine closes. On your own computer, wait half a minute for the machine to start again:

```sh
sleep 30
```

Then, on the machine, fetch the page with the same command as in step 5. Nothing else needs to run first:

```sh
curl "http://[ADDRESS]:8080/"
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

If install stopped at a `missing` line, fix what it names and run `sudo ./nextgen/install` again.

## Taking it away

```sh
sudo ./nextgen/lib/install.sh remove --purge
```

It stops the page, removes the units, the program, the store, `/etc/nextgen` with the token and the secrets root key, and the gateway's system user. It leaves `runsc` in `/usr/local/bin`, the packages install added, and an empty `/var/tmp/nextgen-images`. Without `--purge` it keeps the store and the settings, and a second install serves what was declared.

## Next

- A larger page: `experiments/first-build/examples/home4` is a real web server with its configuration declared as files.
- What a route, a name, a refusal and a sign-in will look like on the first day: `experiments/first-build/plans/first-fifteen-minutes.md`.

## Measured runs

Each row is one run of `experiments/first-build/scripts/first/measure.sh` on a fresh machine. Steps are the commands typed; files, those that made or changed a file; copied, values copied by hand from one command's output into another; retries, a command run again; guesses, a command the page did not give, or a stop. Times are minutes and seconds: the commands' own time plus the copy of the bundle, with install, the pull and the reboot as parts of it (the reboot includes the half minute step 6 asks for). Thinking is the time between commands, beside the total.

| Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 | 46bfec0cab79 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 1:03 | 0:29 | 0:01 | 0:31 | 0:20 |
| 8 | 46bfec0cab79 | a fresh agent | 11 | 1 | 2 | 0 | 0 | 1:04 | 0:29 | 0:01 | 0:31 | 0:18 |
