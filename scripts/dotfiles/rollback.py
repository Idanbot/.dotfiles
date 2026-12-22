"""Record only confirmed configuration writes for this apply attempt."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

HOME = Path.home()


def fingerprint(path):
    """Match type, mode, contents and identity. Never follow a leaf symlink."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return ["absent", "-", "-"]
    identity = [info.st_dev, info.st_ino]
    mode = f"{stat.S_IMODE(info.st_mode):o}"
    if stat.S_ISDIR(info.st_mode):
        # Child writes change directory timestamps.
        return ["directory", mode, "-", *identity]
    if stat.S_ISLNK(info.st_mode):
        digest = hashlib.sha256(os.fsencode(os.readlink(path))).hexdigest()
        kind, mode = "symlink", "-"
    elif stat.S_ISREG(info.st_mode):
        with open(path, "rb", opener=lambda p, flags: os.open(p, flags | os.O_NOFOLLOW)) as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        kind = "file"
    else:
        raise ValueError("Unsupported destination type")
    if path.lstat().st_ctime_ns != info.st_ctime_ns:
        raise ValueError("Destination changed during inspection")
    return [kind, mode, digest, *identity, info.st_ctime_ns]


def original(backup):
    entries = {}
    for line in (backup / "manifest.tsv").read_text().splitlines()[1:]:
        rel, kind, mode, digest = line.split("\t")
        if kind == "symlink":
            # The backup digest includes readlink's trailing newline.
            digest = fingerprint(backup / "files" / rel)[2]
        entries[rel] = [kind, mode, digest]
    return entries


def entries(source):
    # Read just the hash and permission receipts. Never dump chezmoi's other buckets.
    raw = subprocess.check_output(
        ["chezmoi", "state", "get-bucket", "--bucket=entryState", f"--source={source}"],
        stderr=subprocess.DEVNULL, timeout=30,
    )
    state = json.loads(raw)
    if not isinstance(state, dict):
        raise ValueError("Invalid chezmoi entry state")
    return state


def matches(receipt, live):
    if not isinstance(receipt, dict):
        return False
    kind, mode, digest = live[:3]
    if kind == "directory":
        return receipt.get("type") == "dir" and receipt.get("mode", -1) & 0o777 == int(mode, 8)
    if kind not in ("file", "symlink") or receipt.get("type") != kind:
        return False
    return receipt.get("contentsSHA256") == digest and (
        kind == "symlink" or receipt.get("mode") == int(mode, 8)
    )


def begin(backup, journal, writes, source, args):
    targets = {Path(arg) for arg in args if os.path.isabs(arg)}
    recursive = "--recursive=false" not in args
    state = entries(source)
    before = {}
    for rel, saved in original(backup).items():
        path = HOME / rel
        if targets and path not in targets and not (recursive and targets.intersection(path.parents)):
            continue
        live = fingerprint(path)
        if (live if rel in writes else live[:3]) != writes.get(rel, saved):
            raise ValueError("Destination changed since backup")
        before[rel] = [live, state.get(str(path))]
    (journal / "pending.json").write_text(json.dumps(before))


def finish(journal, writes, source):
    state = entries(source)
    for rel, (old, previous) in json.loads((journal / "pending.json").read_text()).items():
        path = HOME / rel
        receipt = state.get(str(path))
        live = fingerprint(path)
        if live == old:
            continue
        # A stale receipt or a concurrent save is insufficient evidence.
        writes.pop(rel, None)
        if receipt != previous and matches(receipt, live):
            writes[rel] = live


def merge(backup, writes, candidate, rel):
    path = HOME / rel
    approved = fingerprint(Path(candidate))
    saved = original(backup)[rel]
    if approved[0] != "file" or fingerprint(path)[:3] != saved:
        raise ValueError("Merge destination changed since backup")
    os.replace(candidate, path)
    live = fingerprint(path)
    # Renaming changes ctime, but the inode, mode and digest must still match.
    if live[:-1] != approved[:-1]:
        raise ValueError("Merge changed during publication")
    writes[rel] = live


def rollback(backup, writes):
    saved = original(backup)
    # Children first so rmdir can only undo creation of an empty directory.
    for rel in sorted(writes, key=lambda name: name.count("/"), reverse=True):
        path = HOME / rel
        expected = writes[rel]
        kind, mode, _ = saved[rel]
        if path.parent.resolve() != path.parent or fingerprint(path) != expected:
            print("Preserved a changed destination", file=sys.stderr)
            continue
        if kind == "absent":
            if expected[0] == "directory":
                try:
                    path.rmdir()
                except OSError:
                    print("Preserved a nonempty or busy directory", file=sys.stderr)
            else:
                path.unlink()
        elif kind == "directory":
            path.chmod(int(mode, 8))
        else:
            with tempfile.TemporaryDirectory(dir=path.parent, prefix=".dotfiles-restore.") as tmp:
                payload = Path(tmp) / "payload"
                shutil.copy2(backup / "files" / rel, payload, follow_symlinks=False)
                if kind == "file":
                    payload.chmod(int(mode, 8))
                    if rel == ".zshrc":
                        # Leave any independently created bytecode alone.
                        os.utime(payload)
                if fingerprint(payload)[:3] != saved[rel]:
                    raise ValueError("Backup payload changed")
                if path.parent.resolve() == path.parent and fingerprint(path) == expected:
                    os.replace(payload, path)


def main():
    action, directory, backup_dir, *args = sys.argv[1:]
    journal, backup = Path(directory), Path(backup_dir)
    record = journal / "writes.json"
    writes = json.loads(record.read_text()) if record.exists() else {}
    if action == "rollback":
        rollback(backup, writes)
        return
    if action == "begin":
        begin(backup, journal, writes, args[0], args[1:])
        return
    if action == "finish":
        finish(journal, writes, args[0])
    elif action == "merge":
        merge(backup, writes, *args)
    else:
        raise ValueError("Unknown rollback operation")
    record.write_text(json.dumps(writes))


if __name__ == "__main__":
    try:
        os.umask(0o077)
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        sys.exit(f"Cannot verify configuration writes ({type(error).__name__}). Review the backup.")
