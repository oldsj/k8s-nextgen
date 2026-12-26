# An application with data

A to-do list, Vikunja, with its own Postgres: put up, used, changed, broken, mended and upgraded.

**This page sets up no backup.** A volume is backed up to a server that you run on another machine and declare as the cluster's backup target, and this page declares none. So the database is on this machine's disk and nowhere else, and there is nothing to restore it from. Try things out here, and keep nothing on it that you would miss.

You need the cluster of [the first page](getting-started.md), steps 1 to 3, made with `--volumes`. Go on in the same folder, which has `nextgen/`, `root.pem` and `page.curl`. Each command is typed as it stands. After it stand the lines to look for.

## 1. Put it up

The declaration came with the bundle. Take a copy to change:

```sh
cp -r nextgen/examples/tasks tasks
cat tasks/app.ts
```

It declares two workloads, the application and its database; a volume for the data of each; and a route. Three things in it are worth a look:

- `calls: [database]` lets the application reach the database. Nothing else can: a workload reaches only what it says it calls.
- Each `image` is named by its digest, so what runs is these bytes and no others.
- `secrets` puts each password into a file that only that program reads. The declaration names the secret, and never holds its value.

**The two secrets come first.** The cluster makes up their values, and shows them to nobody:

```sh
sudo nextgen secret generate tasks-db password
sudo nextgen secret generate tasks secret
```

```text
  password: made by the cluster, and shown to nobody
```

See what it would do, then do it:

```sh
sudo nextgen plan -f tasks/tasks.ts
```

The plan warns, `W0305`, that nothing backs up the two volumes. That is meant.

```sh
sudo nextgen apply -f tasks/tasks.ts
```

```text
converged: 5 outcomes of changeset ...
```

This takes a minute or so, most of it to fetch the images and make the database. The application starts at once, before its database answers, so it may exit and be started again a time or two, and `apply` may show `R0102` for it on the way. It ends well once the database is up.

## 2. Use it

The browser that you signed in on the first page needs no new code here. `curl` stands for it again:

<!-- run: has Vikunja, has no id="code" -->
```sh
curl -K page.curl https://tasks.home.internal/ | grep title
```

```text
<title>Vikunja</title>
```

If it shows a code in place of that, your sign-in has ended: leave out `| grep title`, and admit the code as on the first page.

The application has users of its own, apart from the cluster's. In a real browser you would now register and click. These lines do the same through its API. They make a user with a random password, which is kept in `person.json`:

```sh
install -m 600 /dev/null person.json
echo '{"username":"alex","email":"alex@home.internal","password":"'$(openssl rand -hex 16)'"}' > person.json
curl -K page.curl --json @person.json https://tasks.home.internal/api/v1/register
```

```text
{"id":1,"name":"","username":"alex",...}
```

An application of your own can take the cluster's people instead: on a route that needs a sign-in it reads `X-Nextgen-Subject` and `X-Nextgen-Issuer`, and keys a person on the two together, never on the name in `X-Nextgen-User`, which two people can share. They are the gateway's word only in what comes through it. A workload that `calls` yours reaches it directly and can send any header, so key nobody on these while another workload calls yours: the plan warns of that (W0220) and names the callers.

Log in, which saves a token for ten minutes in `tasks.curl`, and write down a first task:

<!-- run: has Water the plants -->
```sh
install -m 600 /dev/null tasks.curl
curl -K page.curl --json @person.json https://tasks.home.internal/api/v1/login | sed 's/.*"token":"\([^"]*\)".*/header = "Authorization: Bearer \1"/' > tasks.curl
curl -K page.curl -K tasks.curl -X PUT --json '{"title":"Water the plants"}' https://tasks.home.internal/api/v1/projects/1/tasks
```

```text
{"id":1,"title":"Water the plants",...}
```

## 3. See a change before it is made

Whoever is signed in to the cluster can still register at the application. You have your user, so close that. Edit the setting in `tasks/app.ts`, here with `sed`, and ask for the plan:

```sh
sed -i 's/ENABLEREGISTRATION: "true"/ENABLEREGISTRATION: "false"/' tasks/app.ts
sudo nextgen plan -f tasks/tasks.ts
```

```text
~ workload tasks
    env: VIKUNJA_SERVICE_ENABLEREGISTRATION: "true" -> "false"
```

One workload changes, and in it one field. The database is not in the plan, so it is not touched. The plan also warns, `W0304`, that the application is stopped before the new one starts, since only one instance at a time can have its volume. It is away for a few seconds.

```sh
sudo nextgen apply -f tasks/tasks.ts
```

The first line of that ends with `read at index ...`, and a later one begins with `applied at index ...`. An index is a point in the cluster's history. Put the two in this, and it shows what lies between them, on this day or any later one:

<!-- run: put READ, put APPLIED -->
```sh
sudo nextgen diff --from READ --to APPLIED
```

The history of one object has each revision of it, with who wrote it and what it changed:

```sh
sudo nextgen history workload tasks
```

```text
revision 1.1 at index ... by alex, live
...
revision 1.2 at index ... by alex, live
...
```

## 4. Make a mistake, and find it

This is the same file with a wrong digit in the image's digest, so that it names an image that does not exist:

<!-- run: ends 5 -->
```sh
sed 's/sha256:f7dc8428/sha256:00000000/' tasks/tasks.ts > tasks/mistake.ts
sudo nextgen apply -f tasks/mistake.ts
```

```text
  workload tasks: progressing R0101: tasks: image docker.io/vikunja/vikunja@sha256:0000... cannot be pulled: its registry has no such image
not converged: 1 of 1 outcome; changeset ... stays
```

`apply` ends with 5, and what you declared stays declared. Suppose you did not see that, and ask:

```sh
sudo nextgen explain workload tasks
```

```text
R0101 workload tasks in root/home, since ...: the image cannot be pulled
  the node said: the manifest: index.docker.io answers 404: it is not there
  help: check the image's name and its tag or digest, ...
```

`R0101` is a diagnosis: what was seen, and what helps. `sudo nextgen problems` lists every one that is open in the tenant.

The application still answers. The one that runs is stopped only when the image of the next one is there:

<!-- run: has v2.7.1 -->
```sh
curl -K page.curl https://tasks.home.internal/api/v1/info
```

```text
{"version":"v2.7.1",...}
```

To mend it, apply the good file again:

```sh
sudo nextgen apply -f tasks/tasks.ts
sudo nextgen problems
```

```text
converged: 1 outcome of changeset ...
no problems in root/home
```

## 5. Upgrade it

`tasks-upgraded.ts` is the same application with the next release of the server, 2.8.0. The plan shows one field, the image:

```sh
sudo nextgen plan -f tasks/tasks-upgraded.ts
sudo nextgen apply -f tasks/tasks-upgraded.ts
```

<!-- run: has v2.8.0 -->
```sh
curl -K page.curl https://tasks.home.internal/api/v1/info
```

```text
{"version":"v2.8.0",...}
```

The application changes its database by itself when a new release first starts. An older release may not run on what it left, and there is no backup to go back to: read an application's release notes before you upgrade it.

## 6. Restart the machine

<!-- run: reboot -->
```sh
sudo systemctl reboot
```

At a shutdown each program is told to stop and is given its time, which is 30 seconds for this database, before its volume goes. Come back to the same folder. The first line waits for the application, up to two minutes; the others log in again and read the task:

<!-- run: has Water the plants -->
```sh
curl -K page.curl --fail --retry 60 --retry-delay 2 --retry-all-errors --output /dev/null https://tasks.home.internal/api/v1/info
curl -K page.curl --json @person.json https://tasks.home.internal/api/v1/login | sed 's/.*"token":"\([^"]*\)".*/header = "Authorization: Bearer \1"/' > tasks.curl
curl -K page.curl -K tasks.curl https://tasks.home.internal/api/v1/projects/1/tasks
```

```text
[{"id":1,"title":"Water the plants",...}]
```

```sh
sudo nextgen problems
```

```text
no problems in root/home
```

## What this does not do

- **Back anything up**, as said at the top.
- **Change the database's password.** Postgres reads the password file once, when it makes its data. If you generate `tasks-db` again, the application gets the new password and Postgres keeps the old one, and the two no longer agree. Leave that secret as it is.
- **Grow a volume.** Its size is fixed once a workload that mounts it has its place. Choose it with room to spare.
- **Run on a second machine.** This release runs all work on one node.

To take away the application and leave the cluster, delete its objects one by one, those that refer to others first:

<!-- run: not, the task is to be there at the end -->
```sh
sudo nextgen delete route tasks
sudo nextgen delete workload tasks
sudo nextgen delete workload tasks-db
sudo nextgen delete volume tasks-files
sudo nextgen delete volume tasks-db
```

The data of a deleted volume stays on this machine's disk for 7 days, set aside. **A new volume of the same name starts empty**, unless you declare it with `from_copy` and the identity of the deleted one, which the delete printed: then it has that data again, for as long as the copy is there. No command copies a volume or runs a program inside a workload, so what you want to keep for longer you take out through the application itself before you delete it. The copy goes sooner while the room for volumes has under a tenth free, and then perhaps at once. Once the workloads are deleted, `sudo nextgen delete volume tasks-db --plan` says whether that is so now, and deletes nothing. To take away everything, data too, see the end of [the first page](getting-started.md#8-go-on-or-take-it-all-away).
