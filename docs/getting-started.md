# Getting started

One machine, one command, one page behind a sign-in. The second page, [An application with data](an-application.md), goes on from here.

Each command is typed as it stands, in one folder: the one that holds the bundle. After it stand the lines to look for.

## What you need

- A machine or a virtual machine of its own, amd64 or arm64, with Ubuntu 24.04, 2 CPUs, 2 GiB of memory and 20 GiB of free disk. A container will not do.
- A user who may use `sudo`.
- The ports 443, 80 and 7643 free on it, and a way out to the internet, for packages and images.
- The bundle for its processor, `nextgen-amd64.tar.gz` or `nextgen-arm64.tar.gz`. There is none to download yet: the README at the top of the repository has the commands that build one.

These packages:

```sh
sudo apt-get update
sudo apt-get install --yes nftables lvm2 e2fsprogs curl openssl
```

## What this is not

- **Nothing is backed up.** Applications' volumes are backed up only to a server on another machine, which you run yourself and declare, and this page declares none. The cluster itself, with its keys, cannot be brought back from a backup in this release at all. Whatever is lost with this machine's disk is lost for good: the applications' data, the cluster's keys and its root, and your own files in this folder. A cluster that is made again has a new root, which each device must trust anew. Put nothing on it yet that you want to keep.
- The secrets are sealed with a root key that lies on the same disk. Whoever has the disk has both.
- One machine runs all the work. When it is down, everything is.
- **It does not raise itself.** A fix, one of the sandbox too, comes with a newer bundle, and somebody has to give the command (part 8).

## 1. Make the cluster

```sh
tar -xzf nextgen-$(dpkg --print-architecture).tar.gz
sudo nextgen/nextgen install --unsigned --cluster home --person alex --volumes file:8GiB
```

```text
cluster home runs here. alex's credential is /etc/nextgen/credential, which root alone reads
```

`--unsigned` says that you built the bundle yourself, so nobody signed it. Leave it out for one that you fetched. The program that would check that one came with it, so check it first, before you start anything of it, with the public key from this repository. It says `Verified OK`, and then nothing:

<!-- run: not, no bundle is released yet, and there is no key -->
```sh
openssl dgst -sha384 -verify nextgen-release.pem -signature nextgen/SHA256SUMS.sig nextgen/SHA256SUMS
(cd nextgen/ && sha256sum --check --quiet SHA256SUMS)
```

Put your own name for `alex`. The first lines, `met: ...`, are what the machine has to have. If something is missing, all of it is named, each with what to do, and nothing was changed. If the command stops later on, give it again: it goes on from there.

`--volumes file:8GiB` keeps the applications' data in one file of that size on this disk. The name of an empty disk, such as `/dev/sdb`, gives them that disk instead.

The machine now has the control plane, which holds what you declare; a gateway, which serves pages on ports 443 and 80; and a tenant called `root/home`, in which you declare things. All of it starts again with the machine.

`sudo nextgen` acts as you, the admin of the whole cluster:

```sh
sudo nextgen node list
```

Your machine is in the list, and is `live`.

**Your token ends after 90 days.** Before or after that, this makes the next one, on this machine:

<!-- run: not, it is for a day 90 days from now -->
```sh
sudo nextgen token add --person alex --role admin --tenant root --out next.credential
sudo mv next.credential /etc/nextgen/credential
```

## 2. Put up a page

A source file declares what should run. This one has a workload, which is a program from a public image, and a route, which is an address for it:

```sh
cat > page.ts <<'END'
const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  command: ["sh", "-c", "mkdir -p /www && echo 'It works.' > /www/index.html && exec httpd -f -p 8080 -h /www"],
  ports: [{ port: 8080 }],
});

route("page", { host: "page.home.internal", to: page, port: 8080, certificate: "cluster" });
END
```

`certificate: "cluster"` means that the cluster signs the route's certificate itself, so a browser warns until its device trusts the cluster's root (step 6).

See what it would do. Nothing is written:

```sh
sudo nextgen plan -f page.ts
```

```text
+ workload page (new)
+ route page (new)
nothing was written
```

Below each object stand its fields, with every default. The notes at the end say where the route is served and whom it lets in: whoever has a role in the tenant and is signed in. That is you alone.

Now do it:

```sh
sudo nextgen apply -f page.ts
```

```text
converged: 2 outcomes of changeset ...
```

`apply` prints the plan again, writes it, and waits until the page has been ready for ten seconds. What one `apply` writes is a changeset: all of it is written, or none. It ends with 0 if all went well, with 2 if the plan was refused, and with 5 if something failed.

## 3. Open it, and sign in

A browser on another device needs a few steps more (step 6). `curl` on this machine can do all that a browser does. This saves the cluster's root certificate, and a settings file with which `curl` trusts it, finds the cluster's names and keeps cookies:

```sh
sudo nextgen authority root > root.pem
cat > page.curl <<END
silent
show-error
location
header = "Accept: text/html"
cookie = "cookies"
cookie-jar = "cookies"
cacert = "root.pem"
resolve = "*:443:$(sudo nextgen get gateway home --tenant root --field address)"
END
```

Ask for the page as a stranger:

<!-- run: has id="code", has no It works. -->
```sh
curl -K page.curl https://page.home.internal/
```

```text
<p>This browser's code is</p>
<p><strong id="code">...</strong></p>
```

It is not your page. It is the gateway's, and it shows this browser a code of eight letters and digits. Whoever has a token of their own on the root tenant, as you do, admits the browser by that code, and it is then signed in as them. Put the code you see for `CODE`, within five minutes:

<!-- run: put CODE -->
```sh
sudo nextgen sign-in admit CODE --yes
```

```text
alex is signed in there until ...
```

Admit only a code that your own browser shows. Without `--yes` the command says who will be signed in, and asks first. The sign-in lasts twelve hours. Now the page is there:

<!-- run: has It works. -->
```sh
curl -K page.curl https://page.home.internal/
```

```text
It works.
```

To change what the page says, edit the text in `page.ts` and give `sudo nextgen apply -f page.ts` again.

## 4. Restart the machine

<!-- run: reboot -->
```sh
sudo systemctl reboot
```

Come back to the same folder when it is up, and ask again. This keeps trying for up to two minutes:

<!-- run: has It works. -->
```sh
curl -K page.curl --fail --retry 60 --retry-delay 2 --retry-all-errors https://page.home.internal/
```

```text
It works.
```

The page came back by itself, and the browser is still signed in. A `503` before that is the gateway, up before the page is.

## 5. When it did not work

Ask what is wrong:

```sh
sudo nextgen problems
```

```text
no problems in root/home
```

Otherwise each problem has a code, what was seen, what helps and the command to type next, and the command ends with 5.

Ask about one object: what became of it, what of it runs, and what comes next.

```sh
sudo nextgen explain workload page
```

Look for `converged` after the newest revision, and `has been ready for` after the instance, which is the running copy.

- A revision is one version of an object. Each `apply` that changes the object makes the next.
- A generation is one start of the instance. A change that needs a restart makes the next, and so does a program that ended.

Read what the program itself wrote. This page writes nothing, so nothing comes:

```sh
sudo nextgen logs workload page
```

If the program ended and was started again, `--previous` shows what the one before it wrote.

If `nextgen` cannot connect at all, the control plane may be down:

```sh
systemctl status --no-pager nextgen-server nextgen-agent
```

Both are `active (running)`. `sudo journalctl -u nextgen-server` has what it said.

## 6. In a browser on another device

The device must reach this machine, find the names and trust the cluster's root. The plan prints what it needs, also when it changes nothing:

```sh
sudo nextgen plan -f page.ts
```

1. `note[hosts]` ends with a line: an address, `page.home.internal` and `sign-in.home.internal`. Add it to the device's hosts file, `/etc/hosts` on Linux and macOS.
2. `note[root]` has the address of the root certificate, and its fingerprint. Fetch it on the device, with the address of your machine for `ADDRESS`, and print the fingerprint of what came:

   <!-- run: not, it is for another device -->
   ```sh
   curl -o root.pem http://ADDRESS/.nextgen/root.pem
   openssl x509 -in root.pem -outform der | openssl dgst -sha256
   ```

3. Only if it is the same as in the plan, add `root.pem` to the certificates that the device trusts. It is fetched without encryption, so the comparison is what protects you. This root is good for names under `home.internal` and for no others.

Open `https://page.home.internal/`. The browser shows its own code, and you admit it on the cluster's machine as in step 3.

## 7. A second person

This gives Sam a token of their own. A `reader` sees everything in the tenant but its secrets, and changes nothing. An `admin` may change things too.

**Sam cannot sign a browser in with this token.** Only a token on the root tenant admits one, so for that Sam needs `--tenant root` in place of `--tenant root/home`. A `reader` there sees every tenant of the cluster, so give it only to somebody who may.

```sh
sudo nextgen token add --person sam --role reader --tenant root/home --out sam.credential
```

Whoever has the file `sam.credential` is Sam, so hand it over with care. On their own Linux machine they put the bundle's `nextgen` program on their path, and save the file as `~/.config/nextgen/credential`, readable by them alone. The API answers on port 7643. To try it here:

```sh
sudo NEXTGEN_CREDENTIAL=sam.credential nextgen problems
```

To end it, find the token, and put the letters and digits at the start of Sam's line for `HASH`:

```sh
sudo nextgen token list
```

<!-- run: put HASH -->
```sh
sudo nextgen token remove --hash HASH
```

```text
removed: the API refuses it from its next request on. ...
```

With their last token, Sam's browsers are signed out too, within about a second.

## 8. Go on, or take it all away

The next page puts an application with a database on this cluster: [An application with data](an-application.md).

**A newer bundle** is put on the machine by one command, with all that is on it kept. Unpack it in a folder of its own. `--plan` says what would be done and changes nothing: which instances are started again, and how much room it needs.

<!-- run: not, it needs a second bundle; rewrite/scripts/node/raise.sh does it -->
```sh
sudo nextgen raise newer/nextgen --plan
sudo nextgen raise newer/nextgen
```

The control plane is away for some seconds and what runs goes on. If the new one does not come up, the earlier one is put back with everything it had, and the command says why. If the command is cut off, give it again. Once the new control plane serves there is no way back. After that each instance is started again, one after the other, if the bundle brought another sandbox; if one does not come back, the others are left as they are. On a cluster of several machines this one goes first, and then the same command on each of the others. A bundle that you built yourself needs a higher number than the one that is installed (`NUMBER=2 rewrite/bundle/build.sh ...`), and `--unsigned`.

When you are done with the cluster, this removes it with everything it holds: programs, settings, keys, secrets and all data. Nothing brings them back. The name at the end is the cluster's, typed so that no other is removed by mistake.

<!-- run: last -->
```sh
sudo nextgen remove --purge home
```

```text
removed
```

Without `--purge home` the data and the keys stay, and an install with the same words goes on from them.
