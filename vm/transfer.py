#!/usr/bin/env python3
"""transfer.py: pack or unpack a git worktree as one self-verifying bundle.

  python3 vm/transfer.py pack ABS_WORKTREE   > bundle
  python3 vm/transfer.py unpack ABS_NEW_WORKTREE < bundle

The bundle carries the current branch and local commits as a git bundle, the
exact index (staged work), every non-ignored working file (unstaged work and
untracked files), and the sanitized origin URL. Ignored files stay out. A
secret-looking path or private key fails the pack closed. Unpack refuses an
existing destination and builds in a sibling temp directory, so a corrupt,
truncated or partial stream never leaves a destination behind.
"""
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.parse

MAGIC = b"DEN-TRANSFER-BUNDLE-V1\n"
FORMAT = "den-transfer/v1"
MAX_HEADER = 16 * 1024 * 1024

SECRET_BASENAMES = {
    ".netrc",
    ".git-credentials",
    ".npmrc",
    ".pypirc",
    ".claude.json",
    "credentials",
    "credentials.json",
    "secrets",
    "secrets.json",
    "secrets.env",
    "passkey.json",
}
SECRET_COMPONENTS = {".ssh", ".gnupg", ".aws", ".kube"}
SECRET_EXTS = (".pem", ".key", ".p12", ".pfx", ".jks", ".kdbx", ".ppk")
SECRET_NAME_PREFIXES = (
    "id_rsa",
    "id_dsa",
    "id_ecdsa",
    "id_ed25519",
    "id_xmss",
    "id_ecdsa_sk",
    "id_ed25519_sk",
    ".env.local",
    ".env.production",
    ".env.development",
    ".api-keys",
)
SAFE_ENV_FILES = {".env.example", ".env.sample", ".env.template", ".env.dist"}
SECRET_CONTENT = (
    re.compile(rb"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----"),
    re.compile(rb"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(rb"\bgh[pousr]_[A-Za-z0-9]{30,}\b"),
    re.compile(rb"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}\b"),
)


class TransferError(Exception):
    pass


def git_env():
    env = os.environ.copy()
    env.update(
        {
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_OPTIONAL_LOCKS": "0",
            "LC_ALL": "C",
        }
    )
    return env


def run_git(args, cwd=None, input_bytes=None, check=True):
    r = subprocess.run(
        ["git", *args],
        cwd=cwd,
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=git_env(),
    )
    if check and r.returncode != 0:
        msg = r.stderr.decode("utf-8", "replace").strip() or "git failed"
        raise TransferError("git %s: %s" % (args[0] if args else "?", msg))
    return r


def check_abs_path(path, what):
    if not isinstance(path, str) or not path or "\x00" in path:
        raise TransferError("%s path is empty" % what)
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in path):
        raise TransferError("%s path has control characters" % what)
    if not os.path.isabs(path):
        raise TransferError("%s path must be absolute" % what)
    norm = os.path.normpath(path)
    if norm == os.sep or norm == "":
        raise TransferError("%s path is the filesystem root" % what)
    return norm


def check_rel_path(path):
    if not isinstance(path, str) or not path or "\x00" in path:
        raise TransferError("unsafe path in bundle: empty")
    if "\\" in path or path.startswith("/"):
        raise TransferError("unsafe path in bundle: %r" % path)
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in path):
        raise TransferError("unsafe path in bundle: control characters")
    parts = path.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise TransferError("unsafe path in bundle: %r" % path)
    if ".git" in parts:
        raise TransferError("unsafe path in bundle: .git member")
    return path


def secret_path(path):
    parts = path.split("/")
    base = parts[-1]
    lower = base.lower()
    for comp in parts:
        if comp.lower() in SECRET_COMPONENTS:
            return True
    if lower in SECRET_BASENAMES or lower in SAFE_ENV_FILES:
        return lower in SECRET_BASENAMES
    if lower == ".env" or lower.startswith(".env."):
        return lower not in SAFE_ENV_FILES
    if lower.endswith(SECRET_EXTS):
        return True
    if any(lower.startswith(p) for p in SECRET_NAME_PREFIXES):
        return True
    return False


def scan_bytes_for_secret(path, data):
    for rx in SECRET_CONTENT:
        if rx.search(data):
            raise TransferError("secret-looking content in %s; pack refused" % path)


def sanitize_origin(url):
    if url is None:
        return None
    if not isinstance(url, str):
        raise TransferError("origin URL is not a string")
    if not url or any(ord(c) < 0x21 or ord(c) == 0x7F for c in url):
        raise TransferError("origin URL is empty or has control/space characters")
    # scp-like ssh URL: user@host:path (no scheme)
    m = re.match(r"^([A-Za-z0-9._-]+)@([A-Za-z0-9.-]+):(.+)$", url)
    if m and "://" not in url:
        user, host, path = m.groups()
        if user.lower() in ("git", "hg", "svn") or (
            re.match(r"^[A-Za-z0-9._-]{1,32}$", user)
            and not re.match(r"^(ghp_|gho_|sk-|x-access-token$)", user)
        ):
            return "%s@%s:%s" % (user, host, path)
        return "%s:%s" % (host, path)
    if "://" in url:
        u = urllib.parse.urlsplit(url)
        scheme = u.scheme.lower()
        if scheme in ("http", "https"):
            hostport = u.hostname or ""
            if u.port:
                hostport = "%s:%d" % (hostport, u.port)
            path = u.path or ""
            return "%s://%s%s" % (scheme, hostport, path)
        if scheme in ("ssh", "git", "git+ssh", "ssh+git"):
            hostport = u.hostname or ""
            if u.port:
                hostport = "%s:%d" % (hostport, u.port)
            user = u.username
            if user and not re.match(r"^[A-Za-z0-9._-]{1,32}$", user):
                user = None
            if user and re.match(r"^(ghp_|gho_|sk-|x-access-token$)", user):
                user = None
            auth = (user + "@") if user else ""
            return "%s://%s%s%s" % (scheme, auth, hostport, u.path or "")
        if scheme == "file":
            return "file://" + (u.path or "")
        raise TransferError("origin URL scheme is not allowed: %s" % scheme)
    if url.startswith("/"):
        return url
    raise TransferError("origin URL is not a recognized safe URL")


def check_origin_safe(url):
    if url is None:
        return None
    if not isinstance(url, str):
        raise TransferError("origin in bundle is not a string")
    if sanitize_origin(url) != url:
        raise TransferError("origin in bundle is not sanitized")
    return url


def append_value(payload, payload_hash, data):
    offset = payload.tell()
    payload.write(data)
    payload_hash.update(data)
    return {
        "offset": offset,
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
    }


def append_file(payload, payload_hash, path):
    offset = payload.tell()
    h = hashlib.sha256()
    size = 0
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            payload.write(chunk)
            payload_hash.update(chunk)
            h.update(chunk)
            size += len(chunk)
    return {"offset": offset, "size": size, "sha256": h.hexdigest()}


def cmd_pack(worktree):
    root = check_abs_path(worktree, "worktree")
    if not os.path.isdir(root):
        raise TransferError("worktree directory does not exist: %s" % root)
    r = run_git(["rev-parse", "--show-toplevel"], cwd=root, check=False)
    if r.returncode != 0:
        raise TransferError("not a git worktree: %s" % root)
    top = os.path.realpath(r.stdout.decode("utf-8", "replace").strip())
    if top != os.path.realpath(root):
        raise TransferError("path is not the worktree root: %s" % root)

    r = run_git(["rev-parse", "--verify", "HEAD"], cwd=root, check=False)
    if r.returncode != 0:
        raise TransferError("worktree has no HEAD commit")
    head = r.stdout.decode().strip()
    if not re.match(r"^[0-9a-f]{40,64}$", head):
        raise TransferError("unexpected HEAD commit id")

    r = run_git(["symbolic-ref", "-q", "--short", "HEAD"], cwd=root, check=False)
    branch = r.stdout.decode("utf-8", "replace").strip() if r.returncode == 0 else None
    if branch:
        cr = run_git(["check-ref-format", "--branch", branch], cwd=root, check=False)
        if cr.returncode != 0:
            raise TransferError("branch name is not safe")

    r = run_git(["remote", "get-url", "origin"], cwd=root, check=False)
    origin_raw = r.stdout.decode("utf-8", "replace").strip() if r.returncode == 0 else None
    origin = sanitize_origin(origin_raw) if origin_raw else None

    # Index (staged state). Reject unmerged entries and submodules (gitlinks).
    r = run_git(["ls-files", "-s", "-z"], cwd=root)
    index_entries = []
    for rec in r.stdout.split(b"\x00"):
        if not rec:
            continue
        meta, sep, raw_path = rec.partition(b"\t")
        if not sep:
            raise TransferError("malformed git index entry")
        try:
            path = raw_path.decode("utf-8")
        except UnicodeDecodeError:
            raise TransferError("non-UTF-8 path in git index; pack refused")
        check_rel_path(path)
        fields = meta.decode().split()
        if len(fields) != 3:
            raise TransferError("malformed git index entry for %s" % path)
        mode, sha, stage = fields
        if stage != "0":
            raise TransferError("unmerged index entry for %s; resolve conflicts first" % path)
        if mode == "160000":
            raise TransferError("submodule entry %s is not supported" % path)
        if mode not in ("100644", "100755", "120000"):
            raise TransferError("unsupported index mode %s for %s" % (mode, path))
        if not re.match(r"^[0-9a-f]{40,64}$", sha):
            raise TransferError("bad blob id in index for %s" % path)
        index_entries.append({"mode": mode, "sha": sha, "path": path})
    index_entries.sort(key=lambda e: e["path"])
    index_paths = {e["path"] for e in index_entries}

    # Objects in the commits are already in the git bundle; staged blobs that
    # are not reachable from HEAD must travel as extra loose objects.
    reachable = set()
    r = run_git(["rev-list", "--objects", head], cwd=root, check=False)
    if r.returncode != 0:
        raise TransferError("could not list reachable git objects")
    for line in r.stdout.decode("utf-8", "replace").splitlines():
        parts = line.split(" ", 1)
        if parts and parts[0]:
            reachable.add(parts[0])
    extra_objects = []
    for entry in index_entries:
        if entry["sha"] not in reachable:
            extra_objects.append(entry["sha"])
    extra_objects = sorted(set(extra_objects))

    # Working files: tracked (including staged and unstaged edits) plus
    # untracked non-ignored files, excluding deletions and secret paths.
    r = run_git(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root)
    seen = set()
    work_paths = []
    for raw in r.stdout.split(b"\x00"):
        if not raw:
            continue
        try:
            path = raw.decode("utf-8")
        except UnicodeDecodeError:
            raise TransferError("non-UTF-8 path in worktree; pack refused")
        check_rel_path(path)
        if path in seen:
            continue
        seen.add(path)
        if secret_path(path):
            full = os.path.join(root, path)
            if os.path.lexists(full):
                raise TransferError("secret-looking path %s; pack refused" % path)
            continue
        full = os.path.join(root, path)
        if not os.path.lexists(full):
            # A tracked file deleted in the working tree stays deleted.
            continue
        work_paths.append(path)
    work_paths.sort()

    with tempfile.TemporaryDirectory(prefix="den-transfer-pack-") as tmp:
        bundle_path = os.path.join(tmp, "repo.bundle")
        args = ["bundle", "create", bundle_path, "HEAD"]
        if branch:
            args.append("refs/heads/" + branch)
        run_git(args, cwd=root)

        payload = tempfile.TemporaryFile()
        payload_hash = hashlib.sha256()
        files = []
        for path in work_paths:
            full = os.path.join(root, path)
            st = os.lstat(full)
            if os.path.islink(full):
                target_bytes = os.readlink(full).encode("utf-8", "surrogateescape")
                if not target_bytes or b"\x00" in target_bytes:
                    raise TransferError("unsafe symlink target at %s" % path)
                target_str = target_bytes.decode("utf-8", "strict")
                if os.path.isabs(target_str):
                    raise TransferError("absolute symlink target at %s; pack refused" % path)
                norm = os.path.normpath(os.path.join(os.path.dirname(path), target_str))
                if norm == ".." or norm.startswith("../"):
                    raise TransferError("escaping symlink target at %s; pack refused" % path)
                info = append_value(payload, payload_hash, target_bytes)
                info.update({"path": path, "kind": "symlink", "mode": "120000"})
                files.append(info)
            elif os.path.isfile(full) and not os.path.islink(full):
                with open(full, "rb") as fh:
                    # Stream-scan with an overlap larger than the key prefixes.
                    carry = b""
                    while True:
                        chunk = fh.read(1024 * 1024)
                        if not chunk:
                            break
                        scan_bytes_for_secret(path, carry[-512:] + chunk)
                        carry = chunk
                info = append_file(payload, payload_hash, full)
                mode = "100755" if (st.st_mode & 0o111) else "100644"
                info.update({"path": path, "kind": "file", "mode": mode})
                files.append(info)
            else:
                raise TransferError("unsupported file type at %s; pack refused" % path)

        bundle_info = append_file(payload, payload_hash, bundle_path)
        bundle_entry = {
            "offset": bundle_info["offset"],
            "size": bundle_info["size"],
            "sha256": bundle_info["sha256"],
        }
        objects = []
        for sha in extra_objects:
            r = run_git(["cat-file", "blob", sha], cwd=root, check=False)
            if r.returncode != 0:
                raise TransferError("cannot read staged blob %s" % sha)
            info = append_value(payload, payload_hash, r.stdout)
            info["sha"] = sha
            objects.append(info)

        manifest = {
            "format": FORMAT,
            "head": {"commit": head, "branch": branch},
            "origin": origin,
            "index": index_entries,
            "files": files,
            "git_bundle": bundle_entry,
            "objects": objects,
            "payload_size": payload.tell(),
            "payload_sha256": payload_hash.hexdigest(),
        }
        header = json.dumps(manifest, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
        out = sys.stdout.buffer
        out.write(MAGIC)
        out.write(struct.pack(">Q", len(header)))
        out.write(header)
        payload.seek(0)
        while True:
            chunk = payload.read(1024 * 1024)
            if not chunk:
                break
            out.write(chunk)
        out.flush()
        payload.close()
    return 0


def read_exact(fh, n, what):
    buf = b""
    while len(buf) < n:
        chunk = fh.read(n - len(buf))
        if not chunk:
            raise TransferError("truncated bundle while reading %s" % what)
        buf += chunk
    return buf


def parse_manifest(header_bytes):
    try:
        obj = json.loads(header_bytes.decode("utf-8"))
    except Exception:
        raise TransferError("bundle header is not valid JSON")
    if not isinstance(obj, dict) or obj.get("format") != FORMAT:
        raise TransferError("bundle format is not supported")
    head = obj.get("head")
    if not isinstance(head, dict):
        raise TransferError("bundle has no head")
    commit = head.get("commit")
    if not isinstance(commit, str) or not re.match(r"^[0-9a-f]{40,64}$", commit):
        raise TransferError("bundle head commit is invalid")
    branch = head.get("branch")
    if branch is not None:
        if not isinstance(branch, str) or not branch or any(ord(c) < 0x21 for c in branch):
            raise TransferError("bundle branch is invalid")
        if branch.startswith("-") or branch.startswith("/") or branch.endswith("/"):
            raise TransferError("bundle branch is invalid")
    check_origin_safe(obj.get("origin"))
    ps = obj.get("payload_size")
    if not isinstance(ps, int) or ps < 0:
        raise TransferError("bundle payload size is invalid")
    psha = obj.get("payload_sha256")
    if not isinstance(psha, str) or not re.match(r"^[0-9a-f]{64}$", psha):
        raise TransferError("bundle payload digest is invalid")

    def range_ok(entry, label):
        if not isinstance(entry, dict):
            raise TransferError("%s entry is invalid" % label)
        off, size = entry.get("offset"), entry.get("size")
        sha = entry.get("sha256")
        if not isinstance(off, int) or not isinstance(size, int) or off < 0 or size < 0:
            raise TransferError("%s range is invalid" % label)
        if off + size > ps:
            raise TransferError("%s range is outside bundle payload" % label)
        if not isinstance(sha, str) or not re.match(r"^[0-9a-f]{64}$", sha):
            raise TransferError("%s digest is invalid" % label)
        return entry

    range_ok(obj.get("git_bundle"), "git bundle")
    index = obj.get("index")
    if not isinstance(index, list):
        raise TransferError("bundle index is invalid")
    idx_paths = set()
    for entry in index:
        if not isinstance(entry, dict):
            raise TransferError("bundle index entry is invalid")
        path = check_rel_path(entry.get("path"))
        if path in idx_paths:
            raise TransferError("duplicate index path: %s" % path)
        idx_paths.add(path)
        if secret_path(path):
            raise TransferError("secret-looking path in bundle: %s" % path)
        mode = entry.get("mode")
        sha = entry.get("sha")
        if mode not in ("100644", "100755", "120000"):
            raise TransferError("bad index mode for %s" % path)
        if not isinstance(sha, str) or not re.match(r"^[0-9a-f]{40,64}$", sha):
            raise TransferError("bad index object for %s" % path)

    objects = obj.get("objects")
    if not isinstance(objects, list):
        raise TransferError("bundle objects list is invalid")
    obj_by_sha = {}
    for entry in objects:
        range_ok(entry, "object")
        sha = entry.get("sha")
        if not isinstance(sha, str) or not re.match(r"^[0-9a-f]{40,64}$", sha):
            raise TransferError("bad extra object id")
        if sha in obj_by_sha:
            raise TransferError("duplicate extra object id")
        obj_by_sha[sha] = entry

    files = obj.get("files")
    if not isinstance(files, list):
        raise TransferError("bundle files list is invalid")
    file_paths = set()
    for entry in files:
        range_ok(entry, "file")
        path = check_rel_path(entry.get("path"))
        if path in file_paths:
            raise TransferError("duplicate file path: %s" % path)
        file_paths.add(path)
        if secret_path(path):
            raise TransferError("secret-looking path in bundle: %s" % path)
        kind = entry.get("kind")
        mode = entry.get("mode")
        if kind == "file":
            if mode not in ("100644", "100755"):
                raise TransferError("bad file mode for %s" % path)
        elif kind == "symlink":
            if mode != "120000":
                raise TransferError("bad symlink mode for %s" % path)
        else:
            raise TransferError("bad file kind for %s" % path)
    all_paths = file_paths | idx_paths
    for path in all_paths:
        parts = path.split("/")
        for i in range(1, len(parts)):
            parent = "/".join(parts[:i])
            if parent in file_paths:
                raise TransferError("path conflict in bundle: %s" % parent)
    return obj


def payload_slice_reader(payload, entry):
    payload.seek(entry["offset"])

    class Reader:
        def __init__(self):
            self.left = entry["size"]

        def read(self, n=-1):
            if self.left <= 0:
                return b""
            if n is None or n < 0 or n > self.left:
                n = self.left
            data = payload.read(n)
            if not data:
                raise TransferError("bundle payload is short")
            self.left -= len(data)
            return data

    return Reader()


def verify_entry(payload, entry, label):
    r = payload_slice_reader(payload, entry)
    h = hashlib.sha256()
    while True:
        chunk = r.read(1024 * 1024)
        if not chunk:
            break
        h.update(chunk)
    if h.hexdigest() != entry["sha256"]:
        raise TransferError("%s checksum mismatch" % label)


def extract_entry_to_file(payload, entry, path, label):
    r = payload_slice_reader(payload, entry)
    h = hashlib.sha256()
    size = 0
    with open(path, "wb") as fh:
        while True:
            chunk = r.read(1024 * 1024)
            if not chunk:
                break
            fh.write(chunk)
            h.update(chunk)
            size += len(chunk)
    if size != entry["size"] or h.hexdigest() != entry["sha256"]:
        raise TransferError("%s checksum mismatch" % label)


def write_entry_to_path(payload, entry, path, label):
    r = payload_slice_reader(payload, entry)
    h = hashlib.sha256()
    size = 0
    carry = b""
    with open(path, "wb") as fh:
        while True:
            chunk = r.read(1024 * 1024)
            if not chunk:
                break
            if label == "file":
                scan_bytes_for_secret(path, carry[-512:] + chunk)
                carry = chunk
            fh.write(chunk)
            h.update(chunk)
            size += len(chunk)
    if size != entry["size"] or h.hexdigest() != entry["sha256"]:
        raise TransferError("%s checksum mismatch for %s" % (label, entry["path"]))


def cmd_unpack(dest_arg):
    dest = check_abs_path(dest_arg, "destination")
    if os.path.lexists(dest):
        raise TransferError("destination already exists: %s" % dest)

    inp = sys.stdin.buffer
    magic = inp.readline()
    if magic != MAGIC:
        raise TransferError("not a den transfer bundle")
    len_bytes = read_exact(inp, 8, "header length")
    header_len = struct.unpack(">Q", len_bytes)[0]
    if header_len == 0 or header_len > MAX_HEADER:
        raise TransferError("bundle header length is invalid")
    header_bytes = read_exact(inp, header_len, "header")
    manifest = parse_manifest(header_bytes)

    payload = tempfile.TemporaryFile()
    h = hashlib.sha256()
    total = 0
    try:
        while True:
            chunk = inp.read(1024 * 1024)
            if not chunk:
                break
            payload.write(chunk)
            h.update(chunk)
            total += len(chunk)
        if total != manifest["payload_size"]:
            raise TransferError("bundle payload is truncated or has trailing data")
        if h.hexdigest() != manifest["payload_sha256"]:
            raise TransferError("bundle payload checksum mismatch")

        verify_entry(payload, manifest["git_bundle"], "git bundle")
        for index, entry in enumerate(manifest["objects"]):
            verify_entry(payload, entry, "object %d" % index)
        for entry in manifest["files"]:
            verify_entry(payload, entry, "file %s" % entry["path"])

        parent = os.path.dirname(dest)
        if not os.path.isdir(parent):
            try:
                os.makedirs(parent, 0o755)
            except OSError as exc:
                raise TransferError("cannot create destination parent: %s" % exc)
        stage = tempfile.mkdtemp(prefix=".den-transfer-unpack-", dir=parent)
        try:
            build_checkout(stage, manifest, payload, dest)
            if os.path.lexists(dest):
                raise TransferError("destination appeared during unpack: %s" % dest)
            os.rename(stage, dest)
            stage = None
        finally:
            if stage is not None and os.path.isdir(stage):
                shutil.rmtree(stage, ignore_errors=True)
    finally:
        payload.close()
    return 0


def build_checkout(stage, manifest, payload, dest):
    tmp_bundle = os.path.join(stage, ".den-transfer-gitbundle")
    extract_entry_to_file(payload, manifest["git_bundle"], tmp_bundle, "git bundle")

    run_git(["init", "-q", stage])
    head = manifest["head"]
    commit = head["commit"]
    branch = head["branch"]
    if branch:
        ref = "refs/heads/" + branch
        run_git(["fetch", "-q", tmp_bundle, "%s:%s" % (ref, ref)], cwd=stage)
        got = run_git(["rev-parse", "--verify", ref], cwd=stage).stdout.decode().strip()
        if got != commit:
            raise TransferError("bundle branch does not match head commit")
        run_git(["symbolic-ref", "HEAD", ref], cwd=stage)
    else:
        run_git(["fetch", "-q", tmp_bundle, "HEAD:refs/den-transfer/head"], cwd=stage)
        got = run_git(["rev-parse", "--verify", "refs/den-transfer/head"], cwd=stage).stdout.decode().strip()
        if got != commit:
            raise TransferError("bundle head does not match head commit")
        run_git(["update-ref", "--no-deref", "HEAD", commit], cwd=stage)
    os.unlink(tmp_bundle)

    # Extra staged blobs, verified hash-object output equals the declared id.
    for entry in manifest["objects"]:
        r = payload_slice_reader(payload, entry)
        data = r.read()
        if len(data) != entry["size"]:
            raise TransferError("extra object is short")
        if hashlib.sha256(data).hexdigest() != entry["sha256"]:
            raise TransferError("extra object checksum mismatch")
        r2 = run_git(["hash-object", "-w", "--stdin"], cwd=stage, input_bytes=data)
        got = r2.stdout.decode().strip()
        if got != entry["sha"]:
            raise TransferError("extra object id mismatch")

    # Exact index from manifest.
    run_git(["read-tree", "--empty"], cwd=stage)
    if manifest["index"]:
        lines = []
        for entry in manifest["index"]:
            lines.append("%s %s 0\t%s\n" % (entry["mode"], entry["sha"], entry["path"]))
        run_git(["update-index", "--index-info"], cwd=stage, input_bytes="".join(lines).encode())

    # Checkout index content, then overlay working files (unstaged edits and
    # untracked files) and remove tracked paths deleted in the worktree.
    run_git(["checkout-index", "-a", "-f"], cwd=stage)
    file_paths = {entry["path"] for entry in manifest["files"]}
    if manifest["index"]:
        r = run_git(["ls-files", "-z"], cwd=stage)
        for raw in r.stdout.split(b"\x00"):
            if not raw:
                continue
            path = raw.decode("utf-8")
            if path in file_paths:
                continue
            full = os.path.join(stage, path)
            if os.path.lexists(full) and not os.path.isdir(full):
                os.unlink(full)

    for entry in sorted(manifest["files"], key=lambda e: e["path"]):
        path = entry["path"]
        full = os.path.join(stage, path)
        parent_dir = os.path.dirname(full)
        # No manifest entry can be an ancestor of another (validated), and the
        # tree was just created, so parent components are real directories.
        if parent_dir and not os.path.isdir(parent_dir):
            os.makedirs(parent_dir, 0o755)
        if os.path.lexists(full):
            if os.path.isdir(full) and not os.path.islink(full):
                raise TransferError("cannot overwrite directory with file: %s" % path)
            os.unlink(full)
        if entry["kind"] == "symlink":
            r = payload_slice_reader(payload, entry)
            raw = r.read()
            if len(raw) != entry["size"] or hashlib.sha256(raw).hexdigest() != entry["sha256"]:
                raise TransferError("symlink checksum mismatch for %s" % path)
            try:
                target = raw.decode("utf-8", "strict")
            except UnicodeDecodeError:
                raise TransferError("bad symlink target for %s" % path)
            if not target or "\x00" in target or os.path.isabs(target):
                raise TransferError("unsafe symlink target for %s" % path)
            norm = os.path.normpath(os.path.join(os.path.dirname(path), target))
            if norm == ".." or norm.startswith("../"):
                raise TransferError("escaping symlink target for %s" % path)
            os.symlink(target, full)
        else:
            write_entry_to_path(payload, entry, full, "file")
            os.chmod(full, 0o755 if entry["mode"] == "100755" else 0o644)

    origin = manifest.get("origin")
    if origin:
        got = check_origin_safe(origin)
        run_git(["remote", "add", "origin", got], cwd=stage)


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: transfer.py pack ABS_WORKTREE | unpack ABS_NEW_WORKTREE\n")
        return 2
    cmd = argv[1]
    if cmd == "pack":
        if len(argv) != 3:
            sys.stderr.write("usage: transfer.py pack ABS_WORKTREE\n")
            return 2
        return cmd_pack(argv[2])
    if cmd == "unpack":
        if len(argv) != 3:
            sys.stderr.write("usage: transfer.py unpack ABS_NEW_WORKTREE\n")
            return 2
        return cmd_unpack(argv[2])
    sys.stderr.write("transfer.py: unknown command: %s\n" % cmd)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except TransferError as exc:
        sys.stderr.write("transfer: %s\n" % exc)
        sys.exit(1)
    except BrokenPipeError:
        sys.exit(1)
