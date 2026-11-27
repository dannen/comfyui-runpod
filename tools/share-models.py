#!/usr/bin/env python3
"""One local models folder for several ComfyUI projects (local runs only; pods keep their own).

    tools/share-models.py check  PROJECT_DIR...   clashes between the projects' models.txt files
    tools/share-models.py adopt  PROJECT_DIR...   move each project's models/ into the shared
                                                  folder, then make models/ a symlink to it
    tools/share-models.py status PROJECT_DIR...   where each project's models/ points

e.g. from the folder that holds the projects:  comfyui-runpod/tools/share-models.py adopt proj-a proj-b

The shared folder (default: models/ beside the first project; --store DIR) has the same
layout as models.txt's subfolders, so one file serves every project that lists it.
adopt moves files (same filesystem: instant). A file already in the shared folder is
dropped from the project only when it's the same file (inode) or has the same SHA-256;
any other clash stays in the project, is reported, and that project keeps its own models/.
Afterwards each project's models/ holds every project's files: don't point an upload
(tools/r2.sh push, a volume sync) at it. Git: models/ in .gitignore matches folders only,
so ignore the symlink too (/models in .gitignore or .git/info/exclude). Standard library only.
"""

import argparse
import hashlib
import os
import sys
from collections import defaultdict
from pathlib import Path


def sha256(path, cache={}):
    key = path.stat().st_ino
    if key not in cache:
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(16 << 20), b""):
                h.update(block)
        cache[key] = h.hexdigest()
    return cache[key]


def manifest(project):
    """(relative path, sha or '') per entry of models.txt (and models-*.txt)."""
    out = []
    lines = [l for mt in sorted(project.glob("models*.txt")) for l in mt.read_text().splitlines()]
    for line in lines:
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        subdir, url = parts[0], parts[1]
        sha = parts[2] if len(parts) > 2 else ""
        name = os.path.basename(url.removeprefix("r2:").split("?", 1)[0])
        out.append((f"{subdir.strip('/')}/{name}", sha.lower()))
    return out


def check(projects):
    seen = defaultdict(set)
    for p in projects:
        for rel, sha in manifest(p):
            seen[rel].add((sha, p.name))
    bad = 0
    for rel, entries in sorted(seen.items()):
        shas = {s for s, _ in entries if s}
        if len(shas) > 1:
            bad += 1
            print(f"CLASH {rel}:")
            for s, name in sorted(entries):
                print(f"   {s or '(no sha)'}  {name}")
    shared = {rel: sorted(n for _, n in e) for rel, e in seen.items() if len({n for _, n in e}) > 1}
    for rel, names in sorted(shared.items()):
        print(f"shared {rel}: {', '.join(names)}")
    print(f"{len(seen)} files in {len(projects)} projects, {len(shared)} shared, {bad} clashes")
    return bad


def adopt(project, store):
    models = project / "models"
    if models.is_symlink():
        print(f"{project.name}: models/ already -> {os.readlink(models)}")
        return True
    if not models.is_dir():
        models.symlink_to(os.path.relpath(store, project))
        print(f"{project.name}: models/ -> {os.readlink(models)} (it had none)")
        return True
    moved = dropped = 0
    kept = []
    for src in sorted(p for p in models.rglob("*") if p.is_file() or p.is_symlink()):
        rel = src.relative_to(models)
        dst = store / rel
        if src.is_symlink():
            kept.append(f"{rel} (a symlink)")
            continue
        if not dst.exists():
            dst.parent.mkdir(parents=True, exist_ok=True)
            os.rename(src, dst)
            moved += 1
        elif os.path.samefile(src, dst) or (
            src.stat().st_size == dst.stat().st_size and sha256(src) == sha256(dst)
        ):
            src.unlink()
            dropped += 1
        else:
            kept.append(f"{rel} (differs from the shared copy)")
    # Remove the now-empty folders, deepest first.
    for d in sorted((p for p in models.rglob("*") if p.is_dir()), key=lambda p: -len(p.parts)):
        try:
            d.rmdir()
        except OSError:
            pass
    print(f"{project.name}: moved {moved}, dropped {dropped} duplicate(s)")
    if kept:
        print(f"  kept in {project.name}/models (not linked):")
        for k in kept:
            print(f"    {k}")
        return False
    models.rmdir()
    models.symlink_to(os.path.relpath(store, project))
    print(f"  models/ -> {os.readlink(models)}")
    return True


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["check", "adopt", "status"])
    ap.add_argument("projects", nargs="+", type=Path)
    ap.add_argument("--store", type=Path, help="the shared folder (default: models/ beside the first project)")
    a = ap.parse_args()
    projects = [p.expanduser().resolve() for p in a.projects]
    store = (a.store.expanduser() if a.store else projects[0].parent / "models").resolve()
    if store in projects:
        sys.exit(f"ERROR: the shared folder {store} is one of the projects")
    for p in projects:
        if not p.is_dir():
            sys.exit(f"ERROR: no project folder {p}")
        if not any(p.glob("models*.txt")):
            print(f"note: {p.name} has no models.txt: check can't see its files; adopt still compares them by SHA-256")
    if a.cmd == "check":
        sys.exit(1 if check(projects) else 0)
    if a.cmd == "status":
        for p in projects:
            m = p / "models"
            print(f"{p.name}: " + (f"-> {os.readlink(m)}" if m.is_symlink() else "own folder" if m.is_dir() else "none"))
        return
    if check(projects):
        sys.exit("ERROR: fix the clashes above first (two projects want different files at one path)")
    store.mkdir(parents=True, exist_ok=True)
    if store.stat().st_dev != projects[0].stat().st_dev:
        sys.exit(f"ERROR: {store} is on another filesystem; files would be copied, not moved")
    ok = all([adopt(p, store) for p in projects])
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
