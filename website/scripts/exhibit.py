"""Finds, checks and copies the exhibit the home page leads with.

    python scripts/exhibit.py find <root> <site folder> [<card>]
    python scripts/exhibit.py copy <root> <card> <out>

An exhibit is a folder of finished pages, and its card is a file named
exhibit.json that git tracks, or would track. `find` prints `card=` with the
one card the repository holds, or the one site.toml names, and `build=` with
the card's command when its pages are not there yet. It prints `build=` for
the card site.toml names alone: a card the search found that gives a build
and has no pages stops the build, since a card in a vendored folder could
run any command, and says which line names it. With more than one card
and none named it says so and prints nothing. A file of that name the search
finds that is no JSON object with a card's fields is passed over.

`copy` writes the pages to <out>/exhibit and the checked card to
<out>/exhibit.json. An exhibit.json the build wrote among the pages gives
fresher values for every field but `pages` and `build`. It leaves out dot
files and node_modules. Where git tracks the pages' index.html, the build
never runs, so a file git ignores among them, such as a local setting, is
no page, and is left out too.

The pages run their own scripts at the site's address, so the card names
only what the repository holds: a path that leads out of it, the whole
repository and a symbolic link among the pages each stop the build, and so
does a link of the card that names no file the copy serves.
"""

from __future__ import annotations

import json
import math
import os
import re
import shutil
import subprocess
import sys
import unicodedata
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

NAME = "exhibit.json"
IMPORT = re.compile(r"""@import\s+(?:url\(\s*)?["']?([^"')\s;]+)""")


class Loads(HTMLParser):
    """The addresses a page loads code from: its scripts, its stylesheets, the files it preloads and what its style elements import."""

    def __init__(self):
        super().__init__()
        self.found, self.style = [], False

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        rel = set((attrs.get("rel") or "").lower().split())
        if tag == "script" and attrs.get("src"):
            self.found.append(attrs["src"])
        elif tag == "link" and attrs.get("href") and rel & {"stylesheet", "modulepreload", "preload"}:
            self.found.append(attrs["href"])
        self.style = tag == "style"

    def handle_endtag(self, tag):
        self.style = False

    def handle_data(self, data):
        if self.style:
            self.found += IMPORT.findall(data)


def elsewhere(pages: Path, files: list[Path]) -> list[str]:
    """Each page and the address of another site it loads code from. A script may load more, so the pages are still reviewed as code."""
    found = []
    for path in files:
        kind = path.suffix.lower()
        if kind not in (".html", ".htm", ".css"):
            continue
        text = path.read_bytes().decode("utf-8", "replace")
        page = Loads()
        if kind == ".css":
            page.found = IMPORT.findall(text)
        else:
            page.feed(text)
        # A browser reads a backslash in a web address as a slash.
        addresses = dict.fromkeys(address.strip() for address in page.found)
        found += [f"{path.relative_to(pages)} loads {address}" for address in addresses if urlsplit(address.replace("\\", "/")).netloc]
    return found


def stop(card, why: str):
    sys.exit(f"prepare.sh: the exhibit's card {card} {why}")


def not_text(char: str) -> bool:
    """A control character, or a byte of a file name that is not UTF-8, which Python holds as a surrogate."""
    return unicodedata.category(char) in ("Cc", "Cs")


def escaped(path: str) -> str:
    return "".join(repr(char)[1:-1] if not_text(char) else char for char in path)


def listed(root: Path, *args: str) -> list[str] | None:
    """The paths `git ls-files` lists from the root, or None outside git."""
    done = subprocess.run(["git", "-C", str(root), "ls-files", "-z", *args], capture_output=True)
    return [os.fsdecode(path) for path in done.stdout.split(b"\0") if path] if done.returncode == 0 else None


def cards(root: Path, site: str) -> list[str]:
    """Each card of the repository, less those in a folder whose name starts with a dot, in node_modules and in the site's own folder.

    git prints each name as the file system holds it, which need not be
    UTF-8. A card's path goes to prepare.sh as one line of text, so a card
    whose path holds a line break or such a byte is left out.
    """
    paths = listed(root, "--cached", "--others", "--exclude-standard")
    if paths is None:
        paths = [(Path(folder) / NAME).relative_to(root).as_posix() for folder, _, files in os.walk(root) if NAME in files]
    found = set()
    for path in paths:
        parts = path.split("/")
        if parts[-1] != NAME or parts[0] == site or "node_modules" in parts or any(part.startswith(".") for part in parts) or not (root / path).is_file():
            continue
        if any(map(not_text, path)):
            print(f"prepare.sh: {escaped(path)} holds a line break or a byte that is not text in its path, so the site does not read it as an exhibit's card; rename its folder", file=sys.stderr)
            continue
        found.add(path)
    return sorted(found)


class Written(float):
    """A decimal number of a card, with the text the card writes it in, which is what the home page shows."""

    def __new__(cls, text: str):
        number = super().__new__(cls, text)
        number.text = text
        return number


def load(path: Path, shown) -> dict:
    try:
        card = json.loads(path.read_text(encoding="utf-8"), parse_float=Written)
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


def entries(card: dict, shown, field: str, pages: Path, served: set[Path]) -> list[dict]:
    """The card's counts or links, each with a page that is one of the files the site serves for the exhibit."""
    listed = card.get(field, [])
    if not isinstance(listed, list) or not all(isinstance(entry, dict) for entry in listed):
        stop(shown, f"needs {field} as a list of objects")
    kept = []
    for entry in listed:
        label, page = words(entry, shown, "label", True), words(entry, shown, "page", True)
        parts = urlsplit(page)
        # A name no file system takes, such as one that holds %00, is no page either.
        try:
            file = (pages / unquote(parts.path)).resolve()
            file = file / "index.html" if file.is_dir() else file
            there = file in served
        except (OSError, ValueError):
            there = False
        if parts.scheme or parts.netloc or parts.path.startswith("/") or not there:
            stop(shown, f"links {page}, which is no page of the exhibit")
        one = {"label": label, "page": page}
        if field == "counts":
            number = entry.get("number")
            if isinstance(number, bool) or not isinstance(number, (int, float, str)) or (isinstance(number, float) and not math.isfinite(number)):
                stop(shown, f"needs a number for {label}")
            one["number"] = getattr(number, "text", str(number))
        kept.append(one)
    return kept


def meant(root: Path, name: str) -> bool:
    """Whether a file the search found is meant as a card: a JSON object that gives a title, a lead, pages or a build, inside the repository.

    A repository may hold a file of that name that means something else,
    such as a test's data, so another is passed over with a note. A card
    site.toml names is held to the card's rules alone.
    """
    why = ""
    if not (root / name).resolve().is_relative_to(root):
        why = "is a symbolic link that leads out of the repository"
    else:
        try:
            card = json.loads((root / name).read_text(encoding="utf-8"))
            if not isinstance(card, dict) or not {"title", "lead", "pages", "build"} & card.keys():
                why = "is no JSON object that gives a title, a lead, pages or a build"
        except (OSError, ValueError) as error:
            why = f"cannot be read as JSON: {error}"
    if why:
        print(f"prepare.sh: {name} {why}, so the site does not read it as an exhibit's card; name it as exhibit in site.toml to have the build check it", file=sys.stderr)
    return not why


def find(root: Path, site: str, named: str) -> None:
    if named:
        if not (root / named).resolve().is_relative_to(root) or not (root / named).is_file():
            sys.exit(f"prepare.sh: site.toml's exhibit names {named}, which is no file of the repository")
        found = [named]
    else:
        found = [name for name in cards(root, site) if meant(root, name)]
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
        build = words(card, found[0], "build")
        if build and not named:
            stop(found[0], f'gives a build command, which the site runs for the card site.toml names alone: add exhibit = "{found[0]}" under [params] in {site}/site.toml to build and show it, or exhibit = "none" to leave the exhibit out')
        print(f"build={build}")


def copy(root: Path, name: str, out: Path) -> None:
    card = load(root / name, name)
    pages = folder_of(root, name, card)
    if not (pages / "index.html").is_file():
        stop(name, f"has no index.html in {pages.relative_to(root)}: name the folder of the finished pages in pages, and in build the command that writes them")
    held = None
    if listed(root, "--", str(pages / "index.html")):
        held = {root / path for path in listed(root, "--cached", "--others", "--exclude-standard", "--", str(pages)) or []}
    # The files to serve, found before any is read. A symbolic link among them stops the build.
    files = []
    for folder, folders, names in os.walk(pages):
        folders.sort()
        names.sort()
        for part in folders + names:
            path = Path(folder, part)
            if part.startswith(".") or part == "node_modules" or (held is not None and path.is_file() and path not in held):
                (folders if part in folders else names).remove(part)
            elif path.is_symlink():
                stop(name, f"has a symbolic link among its pages, {path.relative_to(root)}: put the file itself there")
        files += [Path(folder, part) for part in names]
    # A card among the pages is read only as one of the files served, so one git ignores is not read.
    shown = name
    if pages / NAME in files and pages / NAME != (root / name).resolve():
        shown = (pages / NAME).relative_to(root)
        card = {**card, **load(pages / NAME, shown)}
    checked = {
        "title": words(card, shown, "title", True),
        "lead": words(card, shown, "lead", True),
        "kind": words(card, shown, "kind"),
        "counts": entries(card, shown, "counts", pages, set(files)),
        "links": entries(card, shown, "links", pages, set(files)),
    }
    # The site's own pages load nothing from another site, and the reader's browser would tell that site of each visit.
    foreign = elsewhere(pages, files)
    if foreign:
        print("prepare.sh: the exhibit's pages load code from another site, which then learns the address of each reader who opens them; serve the files with the pages instead:", file=sys.stderr)
        for line in foreign[:10]:
            print(f"  {line}", file=sys.stderr)
        if len(foreign) > 10:
            print(f"  and {len(foreign) - 10} more", file=sys.stderr)
    for path in files:
        (out / "exhibit" / path.relative_to(pages)).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, out / "exhibit" / path.relative_to(pages))
    (out / NAME).write_text(json.dumps(checked) + "\n", encoding="utf-8")


if __name__ == "__main__":
    top = Path(sys.argv[2]).resolve()
    if sys.argv[1] == "find":
        find(top, sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else "")
    else:
        copy(top, sys.argv[3], Path(sys.argv[4]))
