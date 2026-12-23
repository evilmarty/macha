#!/usr/bin/env python3
import pathlib
import plistlib
import subprocess


def main() -> None:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    files = subprocess.check_output(
        ["git", "ls-files", "-z", "*.plist"],
        cwd=repo_root,
    ).split(b"\0")
    for raw in files:
        if not raw:
            continue
        rel_path = raw.decode()
        with (repo_root / rel_path).open("rb") as f:
            plistlib.load(f)
        print(f"{rel_path}: OK")


if __name__ == "__main__":
    main()
