"""Runs `ng-fetch` as the agent must: a user of its own with no privilege, one folder it may write
in, everything else read-only, no network for `build`, and a gibibyte of memory."""
import json, os, pwd, re, shutil, struct, subprocess

USER = os.environ["FETCH_USER"]
UID = pwd.getpwnam(USER).pw_uid
FOLDERS = os.environ["WORK"] + "/folders"
MOST = 20 << 30


def order(image, arch=None, login=None, most=MOST, private=True):
    """`image` is REPOSITORY:TAG or REPOSITORY@sha256:HEX. `private`: the root lists its registry."""
    if "@sha256:" in image:
        repository, digest = image.split("@sha256:")
        at = {"Digest": digest}
    else:
        repository, tag = image.rsplit(":", 1)
        at = {"Tag": tag}
    if login:
        login = {"user": login[0], "password": login[1].encode().hex()}
    arch = arch or {"aarch64": "Arm64", "x86_64": "Amd64"}[os.uname().machine]
    return {"image": {"Oci": {"repository": repository, "at": at}}, "private": private, "arch": arch, "login": login, "most": most}


def folder(name):
    """An empty folder of its own for one image."""
    path = f"{FOLDERS}/{name}"
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(path)
    os.chown(path, UID, pwd.getpwnam(USER).pw_gid)
    os.chmod(path, 0o700)
    return path


def step(mode, path, what, certificates=None, hosts=None, memory="1G", tools=os.environ["TOOLS"], homes=()):
    """One run of `ng-fetch pull` or `build`; `homes` are the networks that the machine stands in. Gives its answer, or {"none": how it ended}."""
    body = json.dumps(what, separators=(",", ":"), ensure_ascii=False).encode()
    run = ["systemd-run", "--quiet", "--pipe", "--wait", "--collect", f"--working-directory={path}"]
    for p in [
        f"User={USER}", "NoNewPrivileges=yes", "CapabilityBoundingSet=", "ProtectSystem=strict",
        f"ReadWritePaths={path}", f"MemoryMax={memory}", "MemorySwapMax=0", "TasksMax=64", "RuntimeMaxSec=3600",
    ]:
        run += ["-p", p]
    run += ["-E", f"PATH={tools}"]
    if mode == "build":
        run += ["-p", "PrivateNetwork=yes"]
    if certificates:
        run += ["-E", f"SSL_CERT_FILE={certificates}"]
    if hosts:
        run += ["-p", f"BindReadOnlyPaths={hosts}:/etc/hosts"]
    done = subprocess.run(run + [os.environ["NG_FETCH"], mode, *homes], input=struct.pack(">I", len(body)) + body, capture_output=True)
    out = done.stdout
    if done.returncode != 0 or len(out) < 4 or struct.unpack(">I", out[:4])[0] != len(out) - 4:
        return {"none": f"exit {done.returncode}, {len(out)} bytes, {done.stderr.decode(errors='replace')[-300:]}"}
    return json.loads(out[4:])


def both(path, what, **how):
    """`pull` and then `build`, as the agent orders them: the build by the declared digest, or for a
    tag by the one `pull` answered."""
    pulled = step("pull", path, what, **how)
    if "Pulled" not in pulled:
        return pulled
    at = what["image"]["Oci"]["at"]
    if "Tag" in at:
        at = {"Digest": pulled["Pulled"]["manifest"]}
    image = {"Oci": {"repository": what["image"]["Oci"]["repository"], "at": at}}
    return step("build", path, {**what, "image": image, "login": None})


def strays(path):
    """What is in a folder that is neither a blob nor the image file."""
    return [n for n in os.listdir(path) if not re.fullmatch(r"[0-9a-f]{64}|image\.erofs", n)]
