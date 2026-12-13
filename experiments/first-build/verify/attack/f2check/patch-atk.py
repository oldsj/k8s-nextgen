#!/usr/bin/env python3
# f2check: turns a scratch copy of cmd/nextgen/fake_run.go into the checker's own client.
# usage: patch-atk.py PATH/TO/fake_run.go   (the scratch copy, never the worktree's)
import sys

p = sys.argv[1]
assert "/scratchpad/f2check/atk-tree/" in p, "scratch copy only"
s = open(p).read()


def after(anchor, add):
    global s
    assert s.count(anchor) == 1, anchor
    s = s.replace(anchor, anchor + add)


after('\tfe := &fetcher{a: a, c: c, pending: map[string][]string{}, asked: map[string]bool{}}\n', '''\t// f2check: the checker's own client hooks (scratch copy only).
\tf2ctl := os.Getenv("F2A_CTL")
\tf2ask := func(line string) {
\t\tline = strings.TrimSpace(line)
\t\tif line == "" {
\t\t\treturn
\t\t}
\t\tvar q nodeproto.FileRequest
\t\tif err := json.Unmarshal([]byte(line), &q); err != nil {
\t\t\tfmt.Printf("f2a bad ask %q: %v\\n", line, err)
\t\t\treturn
\t\t}
\t\terr := c.Send(nodeproto.Msg{FileRequest: &q})
\t\tfmt.Printf("f2a ask t=%d session=%s protocol=%d instance=%s gen=%d sha256=%s senderr=%v\\n", time.Now().UnixNano(), sess, protocol, q.Instance, q.Generation, q.SHA256, err)
\t}
\tfor _, l := range strings.Split(os.Getenv("F2A_EARLY"), "\\n") {
\t\tf2ask(l)
\t}
''')
after('\t\t\t\tinsts = m.Assign.Instances\n', '''\t\t\t\tfmt.Printf("f2a set t=%d session=%s version=%d instances=%d\\n", time.Now().UnixNano(), sess, m.Assign.Version, len(insts))
\t\t\t\tfor _, x := range insts {
\t\t\t\t\tfl := []string{}
\t\t\t\t\tfor _, f := range x.Files {
\t\t\t\t\t\tif f.Digest != nil {
\t\t\t\t\t\t\tfl = append(fl, fmt.Sprintf("%s:digest:%s:%d:content%d", f.Path, f.Digest.SHA256, f.Digest.Size, len(f.Content)))
\t\t\t\t\t\t} else {
\t\t\t\t\t\t\th := sha256.Sum256(f.Content)
\t\t\t\t\t\t\tfl = append(fl, fmt.Sprintf("%s:inline:%s:%d:mode%d", f.Path, hex.EncodeToString(h[:]), len(f.Content), f.Mode))
\t\t\t\t\t\t}
\t\t\t\t\t}
\t\t\t\t\tfmt.Printf("f2a inst name=%s id=%s gen=%d tenant=/%s files=%v\\n", x.Name, x.Instance, x.Generation, strings.Join(x.Tenant, "/"), fl)
\t\t\t\t}
''')
after('\t\t\tcase m.FileContent != nil:\n', '''\t\t\t\t{
\t\t\t\t\th := sha256.Sum256(m.FileContent.Content)
\t\t\t\t\traw, _ := json.Marshal(m)
\t\t\t\t\tfmt.Printf("f2a answer t=%d sha256=%s error=%q bytes=%d content_sha256=%s\\n", time.Now().UnixNano(), m.FileContent.SHA256, m.FileContent.Error, len(m.FileContent.Content), hex.EncodeToString(h[:]))
\t\t\t\t\tif len(m.FileContent.Content) == 0 {
\t\t\t\t\t\tfmt.Printf("f2a raw %s\\n", raw)
\t\t\t\t\t}
\t\t\t\t}
''')
after('\t\tcase now := <-tick.C:\n', '''\t\t\tif f2ctl != "" {
\t\t\t\tif b, err := os.ReadFile(f2ctl); err == nil {
\t\t\t\t\tos.Remove(f2ctl)
\t\t\t\t\tfor _, l := range strings.Split(string(b), "\\n") {
\t\t\t\t\t\tf2ask(l)
\t\t\t\t\t}
\t\t\t\t}
\t\t\t}
''')
a = '\t\t\t\t\tif fe.assign(insts) != nil {\n'
assert s.count(a) == 1
s = s.replace(a, '\t\t\t\t\tif os.Getenv("F2A_NOFETCH") == "" && fe.assign(insts) != nil {\n')
open(p, 'w').write(s)
print("patched", p)
