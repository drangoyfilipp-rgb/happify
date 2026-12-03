#!/usr/bin/env python3
"""Release notes of a Happify build, in Russian, from the commits since the previous build-* tag.

A commit says what the user gets in a block of its message:

    Что нового:
    - Пункт, как его увидит пользователь
    - Ещё пункт

(the block ends at an empty line). Only those blocks go into the notes; when no commit in the range
has one, the commits' subject lines are listed instead. Usage: happify_release_notes.py [OUT]
"""
import subprocess
import sys

MARK = "что нового:"


def git(*args: str) -> str:
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def previous_tag() -> str | None:
    tags = [t for t in git("tag", "--list", "build-*", "--sort=-v:refname").split() if t]
    return tags[0] if tags else None


def blocks(message: str) -> list[str]:
    out, on = [], False
    for line in message.splitlines():
        if line.strip().lower() == MARK:
            on = True
            continue
        if on:
            if not line.strip():
                on = False
                continue
            item = line.strip()
            if item.startswith(("* ", "• ")):
                item = "- " + item[2:]
            if not item.startswith("- "):
                item = "- " + item
            out.append(item)
    return out


def notes(prev: str | None) -> str:
    rng = [f"{prev}..HEAD"] if prev else ["-n", "30", "HEAD"]
    raw = git("log", "--reverse", "--no-merges", "--format=%s%x1f%B%x1e", *rng)
    items, subjects = [], []
    for entry in raw.split("\x1e"):
        if not entry.strip():
            continue
        subject, _, body = entry.strip("\n").partition("\x1f")
        subjects.append(f"- {subject.strip()}")
        for item in blocks(body):
            if item not in items:
                items.append(item)
    lines = items or subjects
    if not lines:
        lines = ["- Небольшие исправления"]
    return "## Что нового\n\n" + "\n".join(lines) + "\n"


if __name__ == "__main__":
    text = notes(previous_tag())
    if len(sys.argv) > 1:
        with open(sys.argv[1], "w", encoding="utf-8") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
