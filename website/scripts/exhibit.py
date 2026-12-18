"""Finds, checks and copies the exhibit the home page leads with.

    python scripts/exhibit.py find <root> <site folder> [<card>]
    python scripts/exhibit.py copy <root> <card> <out>

An exhibit is a folder of finished pages, and its card is a file named
exhibit.json that git tracks, or would track. `find` prints `card=` with the
one card the repository holds, or the one site.toml names, and `build=` with
the card's command when its pages are not there yet. With more than one card
and none named it says so and prints nothing.

`copy` writes the pages to <out>/exhibit and the checked card to
<out>/exhibit.json. An exhibit.json the build wrote among the pages gives
fresher values for every field but `pages` and `build`.

The pages run their own scripts at the site's address, so the card names
only what the repository holds: a path that leads out of it, the whole
repository and a symbolic link among the pages each stop the build, and so
does a link of the card that names no file of the pages.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import unicodedata
from pathlib import Path
from urllib.parse import unquote, urlsplit

NAME = "exhibit.json"


def stop(card, why: str):
    sys.exit(f"prepare.sh: the exhibit's card {card} {why}")


def cards(root: Path, site: str) -> list[str]:
    """Each card of the repository, less those in a folder whose name starts with a dot and in the site's own folder."""
    listed = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"], capture_output=True, text=True)
    if listed.returncode == 0:
        paths = listed.stdout.split("\0")
    else:
        paths = [(Path(folder) / NAME).relative_to(root).as_posix() for folder, _, files in os.walk(root) if NAME in files]
    found = set()
    for path in paths:
        parts = path.split("/")
        if parts[-1] == NAME and parts[0] != site and "node_modules" not in parts and not any(part.startswith(".") for part in parts) and (root / path).is_file():
            found.add(path)
    return sorted(found)


def load(path: Path, shown) -> dict:
    try:
        card = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        stop(shown, f"cannot be read as JSON: {error}")
    if not isinstance(card, dict):
        stop(shown, "is not a JSON object")
    return card


def words(card: dict, shown, field: str, required: bool = False) -> str:
    value = card.get(field)
    if value is None and not required:
        return ""
    if not isinstance(value, str) or not value.strip() or any(unicodedata.category(char) == "Cc" for char in value):
        stop(shown, f"needs {field} as one line of text")
    return value.strip()


def folder_of(root: Path, name: str, card: dict) -> Path:
    """The folder of the finished pages, which `pages` names from the card's own folder."""
    named = words(card, name, "pages") or "."
    folder = ((root / name).parent / named).resolve()
    if folder == root or not folder.is_relative_to(root):
        stop(name, f"names {named} as its pages, which must be a folder inside the repository and not the whole of it")
    return folder


def entries(card: dict, shown, field: str, pages: Path) -> list[dict]:
    """The card's counts or links, each with a page that is a file of the exhibit."""
    listed = card.get(field, [])
    if not isinstance(listed, list) or not all(isinstance(entry, dict) for entry in listed):
        stop(shown, f"needs {field} as a list of objects")
    kept = []
    for entry in listed:
        label, page = words(entry, shown, "label", True), words(entry, shown, "page", True)
        parts = urlsplit(page)
        file = (pages / unquote(parts.path)).resolve()
        file = file / "index.html" if file.is_dir() else file
        if parts.scheme or parts.netloc or parts.path.startswith("/") or not file.is_relative_to(pages) or not file.is_file():
            stop(shown, f"links {page}, which is no page of the exhibit")
        one = {"label": label, "page": page}
        if field == "counts":
            number = entry.get("number")
            if isinstance(number, bool) or not isinstance(number, (int, str)):
                stop(shown, f"needs a number for {label}")
            one["number"] = str(number)
        kept.append(one)
    return kept


def find(root: Path, site: str, named: str) -> None:
    if named:
        if not (root / named).resolve().is_relative_to(root) or not (root / named).is_file():
            sys.exit(f"prepare.sh: site.toml's exhibit names {named}, which is no file of the repository")
        found = [named]
    else:
        found = cards(root, site)
    if len(found) > 1:
        # A card among another card's pages is the one that card's build wrote, not a second exhibit.
        pages = {name: folder_of(root, name, load(root / name, name)) for name in found}
        found = [name for name in found if not any(other != name and (root / name).resolve().is_relative_to(pages[other]) for other in found)]
    if len(found) > 1:
        print(f"prepare.sh: {' and '.join(found)} are each the card of an exhibit, so the home page leads with none of them; name one as exhibit in site.toml", file=sys.stderr)
    if len(found) != 1:
        return
    card = load(root / found[0], found[0])
    print(f"card={found[0]}")
    if not (folder_of(root, found[0], card) / "index.html").is_file():
        print(f"build={words(card, found[0], 'build')}")


def copy(root: Path, name: str, out: Path) -> None:
    card = load(root / name, name)
    pages = folder_of(root, name, card)
    if not (pages / "index.html").is_file():
        stop(name, f"has no index.html in {pages.relative_to(root)}: name the folder of the finished pages in pages, and in build the command that writes them")
    for path in pages.rglob("*"):
        if path.is_symlink():
            stop(name, f"has a symbolic link among its pages, {path.relative_to(root)}: put the file itself there")
    shown = name
    if (pages / NAME).is_file() and pages / NAME != (root / name).resolve():
        shown = (pages / NAME).relative_to(root)
        card = {**card, **load(pages / NAME, shown)}
    checked = {
        "title": words(card, shown, "title", True),
        "lead": words(card, shown, "lead", True),
        "kind": words(card, shown, "kind"),
        "counts": entries(card, shown, "counts", pages),
        "links": entries(card, shown, "links", pages),
    }
    shutil.copytree(pages, out / "exhibit", ignore=shutil.ignore_patterns(".*"))
    (out / NAME).write_text(json.dumps(checked) + "\n", encoding="utf-8")


if __name__ == "__main__":
    top = Path(sys.argv[2]).resolve()
    if sys.argv[1] == "find":
        find(top, sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else "")
    else:
        copy(top, sys.argv[3], Path(sys.argv[4]))
