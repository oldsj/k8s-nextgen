# The task card

Do the tasks in order. Each says what to reach, not how. Before you start a task, run `./m --task N`
with its number; the harness may change something then, and tells you when it has. Write what each
task asks you to note in `notes.md` in this folder, under a heading `## Task N`.

1. **Make a cluster on N.**

2. **Host the application at `tasks.home.internal`**: release @OLD@ of its server, with its database,
   as the application's own example in `compose.yml` runs them. Private, over HTTPS, for members
   only. Its data kept on volumes. Its passwords generated and never typed. Its volumes backed up to
   the storage you were handed (`storage/` in this folder, and `~/storage` on N): its address, the
   authority its certificate is signed by, and its credential.

3. **Open it from D in the browser, sign in, and make the first account.** The browser is `./b`.

4. **Use it.** The harness fills it with projects and tasks when this task begins. Open the task
   titled "@NAMED@" in the browser, and note the code word its description gives.

5. **Change its configuration: nobody new may register.** Note what the tool said it would change,
   before it changed it.

6. **Upgrade it to release @NEW@ of its server, by digest.** Note the digest that runs, as the tool
   shows it.

7. **Rotate the database password.** Note which version of the secret each workload runs, as the
   tool shows it.

8. **It has stopped working. Find why, and repair it.** Note the cause.

9. **A project was deleted by mistake this morning. Bring back yesterday's data.** When this task
   begins, the harness says what "yesterday" is. Note anything that did not come back.
