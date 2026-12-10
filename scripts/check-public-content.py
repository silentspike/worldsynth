#!/usr/bin/env python3
"""Does what is about to be public hold something that should not be?

  scripts/check-public-content.py                    every file git tracks here, and its name; none of them
                                                     may be one .gitignore keeps out
  scripts/check-public-content.py --tree DIR         every file under DIR instead
  scripts/check-public-content.py --commits BASE     also the messages of BASE..HEAD
  scripts/check-public-content.py --env NAME ...     also the text in these environment variables
                                                     (a pull request's title and description)

General forms only: keys and tokens, addresses of private networks, paths of
somebody's home or work directory, e-mail addresses, links to the session a
commit was written in. A finding names the rule, the file and the line, never
the text that was found: the log of a check is public as well. Exit 1 with
findings, 0 without.

The rules are written so that they do not match themselves ([e] for e).

Binary files are read through their printable strings (six characters or more).
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys

OCTET = r"(?:25[0-5]|2[0-4]\d|1?\d?\d)"
RULES = {
    "private key": r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY",
    "access token": r"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|glpat-[A-Za-z0-9_-]{18,}|npm_[A-Za-z0-9]{30,}"
                    r"|xox[abposr]-[A-Za-z0-9-]{10,}|A(?:KIA|SIA)[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,}|sk-[A-Za-z0-9_-]{24,}"
                    r"|eyJ[A-Za-z0-9_-]{15,}\.eyJ[A-Za-z0-9_-]{15,}\.[A-Za-z0-9_-]{15,})",
    "private network address": rf"(?<![\d.])(?:10\.{OCTET}|192\.168|172\.(?:1[6-9]|2\d|3[01])|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7]))"
                               rf"\.{OCTET}\.{OCTET}(?![\d.]*\d)",
    "home or work path": r"(?<![\w.-])(?:/hom[e]/(?!runner\b|user\b|\$|<)[A-Za-z0-9_][\w.-]*|/Users/(?!runner\b|user\b|\$|<)[A-Za-z0-9_][\w.-]*|/wor[k]/)"
                         r"|[A-Z]:\\Users\\[A-Za-z0-9_]",
    # Of whatever tool: the link alone, and the line that names it at the end of a commit message.
    "link to a session": r"https?://[\w.-]+/code/session[_-]\w|^\s*[A-Z]\w*-Session:\s*\S",
}
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@((?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,})\b")
# In a binary file chance forms an address out of compressed pixels: there only what looks written.
EMAIL_BINARY = re.compile(r"[A-Za-z][A-Za-z0-9._+-]{2,}@((?:[A-Za-z0-9-]{3,}\.)+(?:com|org|net|io|dev|edu|gov|de|eu|uk|fr|ch|at))\b")
EMAIL_DOMAINS = re.compile(r"(?:^|\.)(?:example\.(?:com|org|net)|example|invalid|test|users\.noreply\.github\.com)$", re.I)
EMAILS = {"noreply@anthropic.com", "noreply@github.com", "git@github.com"}
COMPILED = {name: re.compile(rule) for name, rule in RULES.items()}


def rules_hit(text: str, binary: bool = False) -> list[str]:
    hit = [name for name, rule in COMPILED.items() if rule.search(text)]
    for m in (EMAIL_BINARY if binary else EMAIL).finditer(text):
        if m.group(0).lower() not in EMAILS and not EMAIL_DOMAINS.search(m.group(1)):
            return hit + ["e-mail address"]
    return hit


def check_text(where: str, text: str) -> list[str]:
    return [f"{where}:{n}: {rule}" for n, line in enumerate(text.splitlines(), 1) for rule in rules_hit(line)]


def check_file(root: pathlib.Path, name: str) -> list[str]:
    # A name that is a finding itself is not printed either.
    found, shown = [], name
    in_name = rules_hit("/" + name) + rules_hit(name)
    if in_name:
        shown = "(a file whose name is a finding)"
        found += [f"{shown}: {rule}" for rule in dict.fromkeys(in_name)]
    path = root / name
    if path.is_symlink():
        return found + check_text(f"{shown} (link)", os.readlink(path))
    if not path.is_file():
        return found  # a submodule, or a file removed and not yet committed
    data = path.read_bytes()
    if b"\0" in data[:8192]:
        for run in re.findall(rb"[\x20-\x7e]{6,}", data):
            found += [f"{shown} (binary): {rule}" for rule in rules_hit(run.decode("ascii"), binary=True)]
        return list(dict.fromkeys(found))
    return found + check_text(shown, data.decode("utf-8", errors="replace"))


def git(*args: str) -> str:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tree")
    parser.add_argument("--commits")
    parser.add_argument("--env", nargs="*", default=[])
    args = parser.parse_args()
    kept_out = []
    if args.tree:
        root = pathlib.Path(args.tree)
        names = sorted(str(p.relative_to(root)) for p in root.rglob("*") if p.is_symlink() or p.is_file())
        names = [n for n in names if not n.startswith(".git/")]
    else:
        root = pathlib.Path(git("rev-parse", "--show-toplevel").strip())
        names = sorted(n for n in git("-C", str(root), "ls-files", "-z").split("\0") if n)
        kept_out = git("-C", str(root), "ls-files", "-z", "--cached", "--ignored", "--exclude-standard").split("\0")
    found = [f"{name}: tracked, and .gitignore keeps it out" for name in kept_out if name]
    found += [line for name in names for line in check_file(root, name)]
    texts = 0
    if args.commits:
        for sha in git("rev-list", f"{args.commits}..HEAD").split():
            texts += 1
            found += check_text(f"message of {sha[:7]}", git("log", "-1", "--format=%B", sha))
    for name in args.env:
        texts += 1
        found += check_text(f"${name}", os.environ.get(name, ""))
    for line in found:
        print(f"::error::{line}")
    print(f"check-public-content: {len(names)} files and {texts} texts read, {len(found)} findings")
    if not names:
        print("check-public-content: no file read, nothing was checked")
        return 1
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
