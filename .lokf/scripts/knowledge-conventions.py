#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml==6.0.5"]
# ///
# The parser's half of knowledge-conventions.sh: rules 2, 3, 4, 7, 9, 10, 12,
# 13, 14, 15, 16, 17 and 18. That script's header lists the rules, and the
# checks below give the detail.
#
# These rules need a YAML parser, where grep and awk could only approximate.
# Rules 2, 3, 7 and 9 ask whether a scalar is quoted, whether a key holds a
# list or a mapping, whether two files share an id, and whether the block
# parses. Rule 10 compares what a parser reads with what a line reader
# reads. Rule 12 reads a title and a description whole, rules 13 and 14
# compare parsed values, and rule 18 pairs each exclusion with the sources.
# Rules 15, 16 and 17 join the frontmatter to the body and to log.md. Rule
# 4, a body rule, is checked with them.
#
# Usage: knowledge-conventions.py <bundle-dir> [--since <commit> [--head <commit>]]
#
# Same contract as the shell half: one line per finding on stdout, exit 1 if
# any; "OK" and exit 0 if none. The shell half runs it with the sidecar's
# .venv, or through `uv run`, which installs what the dependency block above
# names. Run directly, it needs python3 3.11 or later and pyyaml.
#
# That block names one PyYAML release. A registry never replaces a file, so
# every run installs the files a person reviewed when the pin was set. Where
# uv applies an `exclude-newer` date and the index serves no upload times,
# the shell half lifts the date but keeps the version. The .venv holds what
# uv.lock pins, by hash, which a person reviewed too.
# Move the version here and in knowledge-apply.py together: the skills
# repository's contract holds the two equal.

from __future__ import annotations

import json
import re
import subprocess
import sys
from datetime import datetime
from pathlib import Path

import yaml

# An index and a log are no concept in any folder, as the toolkit reads them,
# and KTL Registrar's diataxis.md is none at the bundle's root.
RESERVED = {"index.md", "log.md"}
ROOT_ONLY = {"diataxis.md"}
OPEN_QUESTION = re.compile(r"^- \d{4}-\d{2}-\d{2}, (human|process):[^ :]+: ")
# An index bullet in the shape knowledge-apply.sh writes: the title linked to
# the concept, then its description. A line that lists two concepts is
# neither one's bullet, so the title holds no closing bracket.
INDEX_BULLET = re.compile(r"^\* \[([^\]]*)\]\(([^)]+)\) - (.*)$")
# The fields the provenance gates read line by line: a concept's id, and the
# actor, time and revision of each event. knowledge-report.sh and the shell
# half read `resource` line by line too, the concept's own and each source's
# and exclusion's, and cut a comment beside it.
GATE_FIELDS = {"id", "by", "at", "revision", "resource"}
# The keys those gates and knowledge-report.sh find an event under.
EVENT_KEYS = {"verified", "generated", "revised", "refuted"}
# The fields of a label that knowledge-report.sh reads from one line at the
# top of the block: a retirement or a draft, the review date, and whether the
# file is a concept at all.
LABEL_FIELDS = {"status", "stale_after", "type"}
# A line that starts in the first column with a name and a colon. A line
# reader takes it for a key of the block wherever it stands.
KEY_LINE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*:")
# A line that knowledge-report.sh takes for a `resource` at any depth.
RESOURCE_LINE = re.compile(r"([ \t]*(?:- )?)resource:")
# The lists those line readers read entry by entry, which must stay in block
# form. A flow form hides each `resource:` from them, so a source that is
# gone fails no rule 5 and never moves, and coverage counts nothing for it.
# A `reason` under `refuted` is free text, and in a flow form a comma or a
# quote in it can read as the end of the value.
BLOCK_LISTS = {"sources", "exclusions", "refuted"}
# What a parser ends a line at and a line reader does not.
UNSEEN_BREAK = re.compile("[\x85\u2028\u2029]")
# What the pen writes only as a backslash escape, in any quotes: a byte order
# mark inside the block, and the last code point. A line reader does not read
# an escape, so the gates could not read the block the pen leaves.
ESCAPED_ALWAYS = re.compile("[\ufeff\U0010ffff]")
# The escapes a `reason` under `refuted` may hold. The gates read the words of
# a reason, and of a parser's escapes they read these and `\t`. A tab is
# refused in either spelling: it makes the pen use double quotes, which
# escape a character above U+FFFF.
REASON_ESCAPES = '"\\/'
# Rule 2's one shape for a time: UTC to the second, as `date -u
# +%Y-%m-%dT%H:%M:%SZ` writes it. knowledge-report.sh reads an offset, a
# fraction and a lower-case `t` or `z` too, but a reader that compares
# strings puts those out of order. A time the report cannot read counts as
# none, so a person's event spelt that way confirms nothing.
UTC_TIME = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
# What a person's confirmation does not cover, for rule 13. In the
# frontmatter these are the trust, lifecycle and usage fields, which record
# who checked what and when rather than what the concept claims. A `refuted`
# event is one of them: recording one on a confirmed concept does not count
# as an edit, so the confirmation stays and the label shows both. In the body
# they are the open questions and the block KTL Registrar derives from the
# frontmatter.
NOT_CLAIMS = {"generated", "verified", "refuted", "status", "stale_after", "timestamp", "usage_window"}
RELATED_START, RELATED_END = "<!-- lokf:related -->", "<!-- /lokf:related -->"
# A base commit as `--since` may name it: no leading dash, so git never reads
# it as an option.
COMMIT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/~^-]*")
# Rule 16's shape for a `sources[].id`: what rule 8 allows in a path segment,
# since the id becomes the fragment of the source's node under its concept.
SOURCE_ID = re.compile(r"[a-z0-9][a-z0-9._-]*")
# A frontmatter delimiter as LOKF section 5 reads one.
LOKF_DELIMITER = re.compile(r"---[ \t]*")
# A footnote reference, and a definition line, which Markdown reads at the
# start of a line with at most three spaces before it.
FOOTNOTE = re.compile(r"\[\^([^\]\s]+)\]")
FOOTNOTE_DEFINITION = re.compile(r"^ {0,3}\[\^([^\]\s]+)\]:[ \t]*(.*)$")
CODE_SPAN = re.compile(r"`[^`]*`")
# Rule 17's log lines: a day heading in rule 1's shape, the three bullet kinds
# the rule reads, and a Markdown link.
DAY_HEADING = re.compile(r"^## (\d{4}-\d{2}-\d{2})$")
LOG_BULLET = re.compile(r"^[*-] \*\*(Added|Deprecation|Removal)\*\*:[ \t]*(.*)$")
MARKDOWN_LINK = re.compile(r"\[([^\]]*)\]\(([^)]+)\)")
# What may follow a concept's title in an Added bullet: the end of the line,
# or one of these, as the pen writes `**Added**: <title>, from ...`.
AFTER_TITLE = ",.:; "


def reserved(path: Path, bundle: Path) -> bool:
    """Whether a file under the bundle is one of its own and no concept."""
    return path.name in RESERVED or (path.name in ROOT_ONLY and path.parent.resolve() == bundle.resolve())


def hidden(path: Path, bundle: Path) -> bool:
    """Whether a name on the path below the bundle starts with a dot: OKF 0.3 leaves it out of the bundle."""
    return any(part.startswith(".") for part in path.relative_to(bundle).parts)


def plain_spellings(fm_text: str) -> list[str]:
    """Rule 10: what a line reader could not read the way a parser does.

    Most checks hold for GATE_FIELDS and EVENT_KEYS alone. A tag, an anchor,
    an alias and a merge key are refused on any field, because a line reader
    resolves none of them, and an alias can stand in for an event or a source
    wherever it sits. The spelling of a key holds for every key at the top of
    the block, since knowledge-report.sh reads `status`, `stale_after` and
    the other fields of a label line by line too, and the value of each
    LABEL_FIELDS key there is held as a GATE_FIELDS value is.
    """
    findings: list[str] = []
    stack: list[dict] = []  # one entry per open collection
    key_rows: set[int] = set()  # the lines a key at the top of the block starts on
    key_marks: set[tuple[int, int]] = set()  # the line and column each key starts at, at any depth
    lines = fm_text.split("\n")
    found = UNSEEN_BREAK.search(fm_text)
    if found:
        # A parser counts these as lines, so its marks no longer index `lines`.
        return [f"a line break a line reader does not see (U+{ord(found.group()):04X})"]
    commented: set[int] = set()  # the lines already reported for a comment
    # The line readers cut their rows at tabs, so a tab inside a value moves
    # every cell after it: an actor out of the cell a gate checks, or a label
    # onto another concept. A parser admits no other control character.
    tabbed = next((row for row, line in enumerate(lines) if "\t" in line), None)
    if tabbed is not None:
        findings.append(f"a tab at line {tabbed + 2}")
    escaped = next(((row, found) for row, line in enumerate(lines) if (found := ESCAPED_ALWAYS.search(line))), None)
    if escaped is not None:
        findings.append(f"a character that the pen writes only as an escape (U+{ord(escaped[1].group()):04X}) at line {escaped[0] + 2}")

    def at(ev) -> str:
        return f"line {ev.start_mark.line + 2}"  # +1 for zero-based, +1 for the opening ---

    def comment_after(ev) -> bool:
        """A `#` comment follows this value on its line. A parser drops it, and a line reader takes it for part of the value: an actor nobody is, or a time no script can compare."""
        row = ev.end_mark.line
        if row in commented or row >= len(lines):
            return False
        rest = re.sub(r"\"[^\"]*\"|'[^']*'", "", lines[row][ev.end_mark.column :])
        if re.search(r"(^|\s)#", rest):
            commented.add(row)
            return True
        return False

    for ev in yaml.parse(fm_text):
        top = stack[-1] if stack else None
        in_value = top is not None and top["kind"] == "map" and not top["expect_key"]
        field = top["key"] if in_value else None
        if isinstance(ev, yaml.AliasEvent):
            findings.append(f"an alias (*{ev.anchor}) at {at(ev)}")
        elif getattr(ev, "anchor", None):
            findings.append(f"an anchor (&{ev.anchor}) at {at(ev)}")
        if isinstance(ev, (yaml.MappingStartEvent, yaml.SequenceStartEvent)) and ev.tag is not None:
            findings.append(f"a tag ({ev.tag}) on a collection at {at(ev)}")
        if isinstance(ev, yaml.ScalarEvent):
            if ev.tag is not None:
                findings.append(f"a tag on '{ev.value}' at {at(ev)}")
            if top is not None and top["kind"] == "map" and top["expect_key"]:
                row = ev.start_mark.line
                if ev.value == "<<" and ev.style is None:
                    findings.append(f"a merge key at {at(ev)}")
                key_marks.add((row, ev.start_mark.column))
                if len(stack) == 1:
                    key_rows.add(row)
                if ev.value in GATE_FIELDS | EVENT_KEYS or len(stack) == 1:
                    # Parsers settle a repeated key in different ways, and a
                    # line reader takes whichever line it meets.
                    if ev.value in top["keys"]:
                        findings.append(f"a second {ev.value} key at {at(ev)}")
                    top["keys"].add(ev.value)
                    if ev.style is not None:
                        findings.append(f"a quoted key ({ev.value}) at {at(ev)}")
                    elif "?" in lines[row][: ev.start_mark.column]:
                        findings.append(f"an explicit key (? {ev.value}) at {at(ev)}")
                    elif not lines[row][ev.end_mark.column :].startswith(":"):
                        findings.append(f"a space before the colon of {ev.value} at {at(ev)}")
                if len(stack) == 1 and ev.start_mark.column != 0 and not top["indented"]:
                    top["indented"] = True
                    findings.append(f"a frontmatter block indented whole at {at(ev)}")
                top["key"] = ev.value
                top["key_row"] = row
                top["expect_key"] = False
                continue
            # The line readers take each line under an event key for a key or
            # an item of the event. A value there that runs over lines can
            # hold a line that reads as `at:` or `by:`, and a plain value
            # where an event belongs is one a line reader may still cut at
            # its colon, as it does `by:human:ada`.
            event_key = stack[0]["key"] if stack and stack[0]["key"] in EVENT_KEYS and (len(stack) > 1 or not stack[0]["expect_key"]) else None
            if event_key:
                if ev.start_mark.line != ev.end_mark.line:
                    findings.append(f"a value spanning lines inside {event_key} at {at(ev)}")
                elif (len(stack) == 1 or (len(stack) == 2 and top["kind"] == "seq")) and not (ev.style is None and ev.value in ("", "~", "null", "Null", "NULL")):
                    findings.append(f"a plain value where {event_key} should hold an event at {at(ev)}")
            if field == "reason" and event_key == "refuted" and ev.style == '"' and ev.start_mark.line == ev.end_mark.line:
                source = lines[ev.start_mark.line][ev.start_mark.column : ev.end_mark.column]
                unread = next((found.group() for found in re.finditer(r"\\(.)", source[1:-1]) if found.group(1) not in REASON_ESCAPES), None)
                if unread:
                    findings.append(f'an escape in a reason other than \\", \\\\ and \\/ ({unread}) at {at(ev)}')
            if field in GATE_FIELDS or (field in LABEL_FIELDS and len(stack) == 1):
                source = lines[ev.start_mark.line][ev.start_mark.column : ev.end_mark.column]
                if ev.style in ("|", ">"):
                    findings.append(f"a block scalar for {field} at {at(ev)}")
                elif ev.start_mark.line != ev.end_mark.line:
                    findings.append(f"a {field} spanning lines at {at(ev)}")
                elif ev.start_mark.line != top["key_row"]:
                    findings.append(f"a {field} on the line below its key at {at(ev)}")
                elif (ev.style == '"' and "\\" in source) or (ev.style == "'" and "''" in source[1:-1]):
                    findings.append(f"an escape in {field} at {at(ev)}")
                elif field in GATE_FIELDS - {"resource"} and comment_after(ev):
                    # The report script cuts a comment from a label field, as every line reader cuts one from a resource.
                    findings.append(f"a comment beside {field} at {at(ev)}")
        if isinstance(ev, (yaml.MappingStartEvent, yaml.SequenceStartEvent)):
            # lokf reads `generated` and `revised` as one mapping each, and the report script reads a list of them.
            if isinstance(ev, yaml.SequenceStartEvent) and field in ("generated", "revised") and len(stack) == 1:
                findings.append(f"a list where {field} should be one mapping at {at(ev)}")
            if field in GATE_FIELDS or (field in LABEL_FIELDS and len(stack) == 1):
                findings.append(f"a collection where {field} should be one scalar at {at(ev)}")
            if (
                ev.flow_style
                and stack
                and stack[0]["key"] in BLOCK_LISTS
                and (len(stack) > 1 or not stack[0]["expect_key"])
                and not any(entry["flow"] for entry in stack)
            ):
                findings.append(f"a flow form inside {stack[0]['key']} at {at(ev)}")
            if in_value:
                top["expect_key"] = True
            if not stack and ev.flow_style:
                findings.append(f"a flow mapping for the whole frontmatter at {at(ev)}")
            stack.append(
                {
                    "kind": "map" if isinstance(ev, yaml.MappingStartEvent) else "seq",
                    "keys": set(),
                    "expect_key": True,
                    "key": None,
                    "key_row": None,
                    "indented": False,
                    "flow_of": field if field in EVENT_KEYS and ev.flow_style else None,
                    "block_of": field if field in EVENT_KEYS and not ev.flow_style and len(stack) == 1 else None,
                    "row": ev.start_mark.line,
                    "flow": ev.flow_style,
                }
            )
            continue
        if isinstance(ev, (yaml.MappingEndEvent, yaml.SequenceEndEvent)):
            closed = stack.pop()
            # A comment can hide the closing bracket a line reader looks for.
            if closed["flow_of"] and any(
                re.search(r"(^|\s)#", re.sub(r"\"[^\"]*\"|'[^']*'", "", line))
                for line in lines[closed["row"] : ev.end_mark.line + 1]
            ):
                findings.append(f"a comment inside the flow form of {closed['flow_of']} at {at(ev)}")
            # A comment line among the events once ended the block for a line
            # reader, which then never read the event below it. One after
            # the last event is outside the block.
            if closed["block_of"]:
                rows = list(range(closed["row"], min(ev.end_mark.line + 1, len(lines))))
                while rows and (not lines[rows[-1]].strip() or lines[rows[-1]].lstrip().startswith("#") or rows[-1] >= ev.end_mark.line):
                    rows.pop()
                for row in rows:
                    if lines[row].lstrip().startswith("#"):
                        findings.append(f"a comment line inside {closed['block_of']} at line {row + 2}")
            continue
        if in_value:
            top["expect_key"] = True
    # A quoted value or a flow form that runs over lines can hold a line a
    # parser reads as text and a line reader as a key. A `generated:` there
    # re-dates the concept's last edit, so a person's earlier confirmation
    # would read as one of the text as it stands. A `resource:` there, at
    # any depth, names a source the concept does not have.
    for row, line in enumerate(lines):
        found = KEY_LINE.match(line)
        if found and row not in key_rows:
            findings.append(f"a line inside a value that reads as the key {found.group()[:-1]} at line {row + 2}")
            continue
        found = RESOURCE_LINE.match(line)
        if found and (row, len(found.group(1))) not in key_marks:
            findings.append(f"a line inside a value that reads as the key resource at line {row + 2}")
    return findings


def split_frontmatter(text: str) -> tuple[str, str] | None:
    lines = text.split("\n")
    if not lines or lines[0] != "---":
        return None
    for i, line in enumerate(lines[1:], start=1):
        if line == "---":
            return "\n".join(lines[1:i]), "\n".join(lines[i + 1 :])
    return None


def find_odd_at(node, where: str) -> list[tuple[str, object]]:
    """Each `at:` that is not a quoted time in rule 2's shape, with where it sits."""
    found: list[tuple[str, object]] = []
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "at" and not utc_time(value):
                found.append((f"{where}at", value))
            found.extend(find_odd_at(value, f"{where}{key}."))
    elif isinstance(node, list):
        for index, item in enumerate(node):
            found.extend(find_odd_at(item, f"{where}[{index}]."))
    return found


def utc_time(value) -> bool:
    """A string in rule 2's shape that names a real moment.

    The pattern alone passes 30 February, which the report and the
    federation build refuse, and 24:00, which only some Pythons read.
    """
    if not isinstance(value, str) or not UTC_TIME.fullmatch(value):
        return False
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return False
    return True


def moment(value) -> str:
    """A time in the one UTC shape rule 11 and knowledge-report.sh compare, or '' for any other shape."""
    if not isinstance(value, str):
        return ""
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        return value + "T00:00:00Z"
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}Z", value):
        return value[:16] + ":00Z"
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z", value):
        return value[:19] + "Z"
    return ""


def listed(frontmatter: dict, field: str) -> list[tuple[int, dict]]:
    """The mapping entries of a list field with their positions in it, a bare mapping read as a one-item list."""
    found = frontmatter.get(field) or []
    if isinstance(found, dict):
        found = [found]
    if not isinstance(found, list):
        return []
    return [(i, e) for i, e in enumerate(found) if isinstance(e, dict)]


def same_material(value) -> str | None:
    """A resource as rule 18 compares it, as `lokf validate` does: `./docs/a.md`, `docs/a.md` and `docs/a.md/` name one material."""
    if not isinstance(value, str) or not value.strip():
        return None
    key = value.strip()
    while key.startswith("./"):
        key = key[2:]
    return key.rstrip("/") or key


def under(value, base: str):
    """A value with each IRI under `base` written as the path after it, in every string it holds."""
    if isinstance(value, str):
        return value.replace(base, "<base_iri>/")
    if isinstance(value, list):
        return [under(v, base) for v in value]
    if isinstance(value, dict):
        return {k: under(v, base) for k, v in value.items()}
    return value


def claims(frontmatter: dict, body: str, base: str = ""):
    """What a person confirms: the frontmatter without NOT_CLAIMS, and the body without its open questions and its lokf:related block, with blank lines and trailing spaces evened out.

    With a `base`, each IRI under it counts as its path after it, so a
    concept that moved with the bundle's `base_iri` still says the same.
    """
    kept = {k: v for k, v in frontmatter.items() if k not in NOT_CLAIMS}
    if base:
        kept, body = under(kept, base), under(body, base)
    if isinstance(kept.get("sources"), list):  # a source's usage_count is a usage signal too
        kept["sources"] = [{k: v for k, v in s.items() if k != "usage_count"} if isinstance(s, dict) else s for s in kept["sources"]]
    out: list[str] = []
    fenced = in_questions = in_related = False
    for line in body.split("\n"):
        line = line.rstrip()
        # The registrar appends its block at the end, after any open questions,
        # and the block holds a `## Related` heading of its own: skip it first.
        if in_related or line.strip() == RELATED_START:
            in_related = line.strip() != RELATED_END
            continue
        if line.startswith("```") or line.startswith("~~~"):
            fenced = not fenced
        elif not fenced and re.match(r"^#{1,2} ", line):
            in_questions = line == "## Open questions"
        if in_questions:
            continue
        if line or (out and out[-1]):
            out.append(line)
    return kept, "\n".join(out).strip("\n")


def git(cwd: Path, *args: str) -> str | None:
    try:
        done = subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, encoding="utf-8", errors="replace", timeout=120)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout if done.returncode == 0 else None


TOPS: dict[Path, Path | None] = {}


def top_of(folder: Path) -> Path | None:
    """The top of the work tree a folder sits in, asked of git once per folder, or None outside git."""
    if folder not in TOPS:
        top = git(folder, "rev-parse", "--show-toplevel")
        TOPS[folder] = Path(top.strip()).resolve() if top else None
    return TOPS[folder]


def base_iri(text: str | None) -> str:
    """The `base_iri` in the frontmatter of a bundle's root index.md, or ''."""
    found = parsed(text) if text else None
    value = found[0].get("base_iri") if found else None
    return value if isinstance(value, str) else ""


def unstamped_edit(path: Path, frontmatter: dict, body: str, bundle: Path) -> str | None:
    """Rule 13: a concept that reads as confirmed by a person still holds the claims they confirmed.

    The label holds while `generated.at` is no later than the confirmation,
    and claims() says what counts as an edit.

    The text the person confirmed is the concept at the newest commit that
    put that confirmation into its frontmatter, which recorded_in finds, so
    the rule can miss an edit but never flags a concept the person saw.
    Parsed values are compared, since knowledge-apply.sh writes the whole
    frontmatter back: a requoted value is no change. A move of the bundle's
    `base_iri` is no edit: the ids and relation targets it carries along are
    compared by their paths under the base each commit held. Outside git, or
    before that commit exists, nothing is said.
    """
    if frontmatter.get("status") == "deprecated":
        return None
    verified = frontmatter.get("verified")
    events = [verified] if isinstance(verified, dict) else verified if isinstance(verified, list) else []
    confirmations = [
        (moment(e.get("at")), e.get("at"), str(e.get("by")))
        for e in events
        if isinstance(e, dict) and str(e.get("by", "")).startswith("human:") and moment(e.get("at"))
    ]
    if not confirmations:
        return None
    confirmed_at, written, by = max(confirmations)
    generated = frontmatter.get("generated")
    stamp = moment(generated.get("at")) if isinstance(generated, dict) else moment(frontmatter.get("timestamp"))
    if stamp > confirmed_at:
        return None  # it already reads as edited since that confirmation
    real = path.resolve()
    top_path = top_of(real.parent)
    if top_path is None:
        return None
    try:
        name = real.relative_to(top_path).as_posix()
    except ValueError:
        return None
    where = recorded_in(top_path, name, (by, str(written)))
    if where is None:
        return None
    commit, (frontmatter_then, body_then) = where
    if claims(frontmatter_then, body_then) == claims(frontmatter, body):
        return None
    index = bundle.resolve() / "index.md"
    base_now = base_iri(index.read_text(encoding="utf-8", errors="replace")) if index.is_file() else ""
    base_then = base_iri(git(index.parent, "show", f"{commit}:./index.md"))
    if base_now and base_then and base_now != base_then:
        if claims(frontmatter_then, body_then, base_then) == claims(frontmatter, body, base_now):
            return None
    return (
        f"{path}: changed since {by} confirmed it ({confirmed_at[:10]}, in {commit[:7]}), and `generated` was not "
        "restamped, so it still reads as confirmed - knowledge-apply.sh restamps every change it writes; by hand, "
        f"move generated.at to the time of the change, or have {by} confirm it again"
    )


def human_events(frontmatter: dict) -> set[tuple[str, str]]:
    """The (actor, time) of each `verified` event a person recorded."""
    verified = frontmatter.get("verified")
    events = [verified] if isinstance(verified, dict) else verified if isinstance(verified, list) else []
    return {
        (str(e.get("by")), str(e.get("at")))
        for e in events
        if isinstance(e, dict) and str(e.get("by", "")).startswith("human:")
    }


def parsed(text: str | None) -> tuple[dict, str] | None:
    """A concept's frontmatter and body as git holds them, or None when there is no such file or no mapping."""
    if text is None:
        return None
    split = split_frontmatter(text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n"))
    if split is None:
        return None
    try:
        frontmatter = yaml.safe_load(split[0])
    except yaml.YAMLError:
        return None
    return (frontmatter, split[1]) if isinstance(frontmatter, dict) else None


def before_in(top: Path, parent: str, commit: str, name: str, ident) -> tuple[str, tuple[dict, str] | None]:
    """The concept as a parent of a commit holds it: its path there, and what it says, or None.

    With no file at the same path, a file the commit deletes that has the
    same id is the concept before a rename.
    """
    text = git(top, "show", f"{parent}:{name}")
    if text is not None:
        return name, parsed(text)
    if not isinstance(ident, str) or not ident:
        return name, None
    gone = git(top, "diff-tree", "--no-commit-id", "--name-only", "-r", "--diff-filter=D", parent, commit) or ""
    for old in gone.splitlines():
        if not old.endswith(".md"):
            continue
        found = parsed(git(top, "show", f"{parent}:{old}"))
        if found is not None and found[0].get("id") == ident:
            return old, found
    return name, None


def recorded_in(top: Path, name: str, event: tuple[str, str]) -> tuple[str, tuple[dict, str]] | None:
    """The newest commit that put a person's event into a concept's frontmatter, and the concept as that commit holds it.

    `git log -S` also names a commit that repeats the event's time in the
    body, so each candidate is parsed: the answer is the commit whose
    frontmatter holds the event and whose parents' do not. The search
    follows a rename to the concept's earlier path.
    """
    start = "HEAD"
    for _ in range(64):  # one round per rename of the concept
        moved = None
        for line in (git(top, "log", "--format=%H %P", "-S" + event[1], start, "--", name) or "").splitlines():
            commit, *parents = line.split()
            now = parsed(git(top, "show", f"{commit}:{name}"))
            if now is None or event not in human_events(now[0]):
                continue
            holders = []
            for parent in parents:
                old, earlier = before_in(top, parent, commit, name, now[0].get("id"))
                if earlier is not None and event in human_events(earlier[0]):
                    holders.append((parent, old))
            if not holders:
                return commit, now
            renamed = [held for held in holders if held[1] != name]
            if renamed:
                moved = renamed[0]
                break
        if moved is None:
            return None
        start, name = moved
    return None


def verdict_edits(bundle: Path, since: str, head: str = "HEAD") -> list[str]:
    """Rule 14: a commit that records a person's confirmation changes the verdict, not what the concept says.

    Rule 13 compares with the commit that recorded the confirmation, so an
    edit made in that same commit would read as confirmed. Each commit after
    `since`, up to `head`, that touches the bundle is read against every
    parent, as the provenance job reads one. The gate names the pull
    request's last commit as `head`: its checkout is a merge into the base,
    and HEAD would add the commits the base gained since. One that adds a `human:` event no parent holds
    may change the concept's claims only when `generated.by` names that same
    person, which is how Correct now records an edit the person made. A
    merge that brings in a confirmation made elsewhere adds nothing new, so
    it is never read as one. A renamed concept is read against the file it
    was, which before_in finds by its id, so a rename alone claims nothing.
    Outside git nothing is said.
    """
    if not COMMIT.fullmatch(since):
        return [f"rule 14: '{since}' is not a commit - pass the base the pull request was opened against"]
    if not COMMIT.fullmatch(head):
        return [f"rule 14: '{head}' is not a commit - pass the last commit of the pull request"]
    real = bundle.resolve()
    top = git(real, "rev-parse", "--show-toplevel")
    if top is None:
        return []
    top_path = Path(top.strip())
    if git(top_path, "rev-parse", "--verify", "--quiet", since + "^{commit}") is None:
        return [f"rule 14: the base commit {since} is not in this clone's history - check out the full history"]
    if git(top_path, "rev-parse", "--verify", "--quiet", head + "^{commit}") is None:
        return [f"rule 14: the head commit {head} is not in this clone's history - check out the full history"]
    rel = real.relative_to(top_path.resolve()).as_posix()
    findings: list[str] = []
    for commit in (git(top_path, "rev-list", "--reverse", f"{since}..{head}", "--", rel) or "").split():
        parents = (git(top_path, "rev-list", "--parents", "-n", "1", commit) or "").split()[1:]
        names: set[str] = set()
        for parent in parents or [""]:
            against = [parent, commit] if parent else ["--root", commit]
            out = git(top_path, "diff-tree", "--no-commit-id", "--name-only", "-r", "--diff-filter=AM", *against, "--", rel)
            names.update(n for n in (out or "").splitlines() if n.endswith(".md") and not reserved(top_path / n, real))
        for name in sorted(names):
            now = parsed(git(top_path, "show", f"{commit}:{name}"))
            if now is None:
                continue
            frontmatter, body = now
            before = [before_in(top_path, parent, commit, name, frontmatter.get("id"))[1] for parent in parents]
            held: set[tuple[str, str]] = set()
            for earlier in before:
                if earlier is not None:
                    held |= human_events(earlier[0])
            added = human_events(frontmatter) - held
            if not added or any(e is not None and claims(e[0], e[1]) == claims(frontmatter, body) for e in before):
                continue
            generated = frontmatter.get("generated")
            author = str(generated.get("by")) if isinstance(generated, dict) else ""
            for by in sorted({by for by, _ in added} - {author}):
                findings.append(
                    f"{name}: commit {commit[:7]} records a confirmation by {by} and changes what the concept says - "
                    f"record the verdict in a commit of its own, or as Correct now, with generated.by set to {by}"
                )
    return findings


def footnotes(path: Path, frontmatter: dict, body: str) -> list[str]:
    """Rule 16: each footnote in the body joins a claim to one of the concept's `sources` entries, by that entry's `id`.

    A reference `[^label]` and a definition line `[^label]: text` each use
    an id the entry list holds. Each id is cited at least once, each cited
    label has its definition line, and the definition holds the entry's
    `resource` verbatim, so a reader sees the source beside the claim and
    the footnote cannot drift from its entry. A footnote mark in a code
    fence or a code span is an example, not a reference. OKF v0.2 section
    5.1 says a footnote whose label equals `id` attributes the claim to that
    entry. Within the concept one id names one resource and at most one
    excerpt: lokf names the source's node `<concept IRI>#<id>`, so two
    entries with one id are one node, and LOKF's SHACL shapes allow a node
    one excerpt. Two concepts may use the same id for different sources.
    """
    findings: list[str] = []
    sources = frontmatter.get("sources")
    entries = [sources] if isinstance(sources, dict) else sources if isinstance(sources, list) else []
    ids: dict[str, str] = {}
    materials: dict[str, list[str]] = {}
    quotes: dict[str, list[str]] = {}
    for entry in entries:
        if not isinstance(entry, dict) or entry.get("id") is None:
            continue
        label = str(entry["id"])
        resource = entry.get("resource")
        resource = resource if isinstance(resource, str) else ""
        if not SOURCE_ID.fullmatch(label):
            findings.append(
                f"{path}: sources[].id {json.dumps(label)} is not lowercase a-z, 0-9, '.', '_', '-' - "
                "the id mints the source's node under its concept, so write it as rule 8 has a path written"
            )
        ids.setdefault(label, resource)
        # One material however it is written: `./docs/a.md` and `docs/a.md`
        # are one resource, as rule 18 reads them.
        material = same_material(resource) or resource
        if material not in materials.setdefault(label, []):
            materials[label].append(material)
        # Compared as lokf compares them: the exact text, and only where given.
        if isinstance(entry.get("excerpt"), str) and entry["excerpt"] not in quotes.setdefault(label, []):
            quotes[label].append(entry["excerpt"])
    for label, named in sorted(materials.items()):
        if len(named) > 1:
            findings.append(
                f"{path}: sources[].id {label} names more than one resource: {'; '.join(m or '(no resource)' for m in named)} - "
                "one id names one resource in a concept, since the id mints one source node; give each resource an id of its own"
            )
    for label, quoted in sorted(quotes.items()):
        if len(quoted) > 1:
            shown = "; ".join(json.dumps(q[:40] + ("..." if len(q) > 40 else "")) for q in quoted)
            findings.append(
                f"{path}: sources[].id {label} carries more than one excerpt: {shown} - "
                "one id is one source node, which holds one excerpt; give each other passage an id of its own"
            )
    referenced: set[str] = set()
    defined: dict[str, str] = {}
    fenced = False
    for line in body.split("\n"):
        if line.startswith("```") or line.startswith("~~~"):
            fenced = not fenced
            continue
        if fenced:
            continue
        m = FOOTNOTE_DEFINITION.match(line)
        if m:
            defined.setdefault(m.group(1), m.group(2))
            continue
        referenced.update(FOOTNOTE.findall(CODE_SPAN.sub("", line)))
    for label in sorted((referenced | set(defined)) - set(ids)):
        findings.append(
            f"{path}: footnote [^{label}] names no sources[].id - give the entry it cites the id {label}, "
            "or cite an id the frontmatter holds"
        )
    for label, resource in sorted(ids.items()):
        if label not in referenced:
            findings.append(f"{path}: sources[].id {label} is cited by no footnote - write [^{label}] after a claim it backs, or drop the id")
        elif label not in defined:
            findings.append(
                f'{path}: footnote [^{label}] has no definition line - add "[^{label}]: {resource}, <where in it>" at the end of the body'
            )
        if label in defined and resource and resource not in defined[label]:
            findings.append(
                f"{path}: footnote definition [^{label}] does not quote its resource {resource} - "
                "write the resource value in it verbatim, so the footnote cannot drift from its entry"
            )
    return findings


def bullet_target(text: str, bundle: Path) -> tuple[Path | None, str]:
    """The file a log bullet links, and the link's text, or (None, '') when it holds no link to a file.

    The first link decides, and its path is read as successors() in
    knowledge-report.sh reads a Deprecation line: against the bundle root,
    with one leading `../` or `./` stripped.
    """
    m = MARKDOWN_LINK.search(text)
    if m is None or "://" in m.group(2):
        return None, ""
    return bundle / re.sub(r"^(\.\./|\./)", "", m.group(2)), " ".join(m.group(1).split())


def bullet_head(text: str) -> str:
    """A log bullet's text up to its first ',', '.', ':' or ';', links replaced by their text and whitespace collapsed: the title as the pen writes an Added or a Removal line."""
    plain = MARKDOWN_LINK.sub(lambda m: m.group(1), text)
    return " ".join(re.split(r"[,.:;]", plain, maxsplit=1)[0].split())


def bullet_names(bullet: dict, bundle: Path) -> set[str]:
    """What a bullet names, for matching an Added or Deprecation bullet with a Removal: the linked path, the link's text and the head."""
    path, link_text = bullet_target(bullet["text"], bundle)
    found = {str(path), link_text} if path is not None else set()
    found.add(bullet_head(bullet["text"]))
    return found - {""}


def starts_with_title(text: str, titles: set[str]) -> bool:
    """The text, whitespace collapsed, starts with a concept's title, followed by the end of the line or one of AFTER_TITLE."""
    collapsed = " ".join(text.split())
    return any(collapsed.startswith(t) and (len(collapsed) == len(t) or collapsed[len(t)] in AFTER_TITLE) for t in titles if t)


def logged_writes(bundle: Path, titles: set[str], since: str) -> list[str]:
    """Rule 17: each `**Added**` and `**Deprecation**` bullet in log.md names a concept the bundle holds.

    A bullet that holds a Markdown link names the concept its first link
    resolves to, as bullet_target reads it. Any other bullet starts with a
    concept's title, as the pen writes an Added line. With `--since`, the
    bullets read are the ones `git diff` shows added to log.md since that
    base, in the working tree; without it, or where git cannot diff, the
    ones under the newest day heading, where the latest run's claims sit. A
    `**Removal**` bullet under the same or a newer day that names the same
    path or title excuses a bullet whose concept is gone. A wrapped bullet
    is read with its continuation lines joined.
    """
    log = bundle / "log.md"
    if not log.is_file():
        return []
    text = log.read_bytes().decode("utf-8", errors="replace").lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    bullets: list[dict] = []
    day = first_day = ""
    current: dict | None = None
    for line in text.split("\n"):
        if line.startswith("## "):
            m = DAY_HEADING.match(line)
            day = m.group(1) if m else ""  # under a heading rule 1 reports, nothing is read
            first_day = first_day or day
            current = None
            continue
        b = LOG_BULLET.match(line)
        if b and day:
            current = {"day": day, "kind": b.group(1), "text": b.group(2), "line": line}
            bullets.append(current)
        elif current is not None and line[:1] in (" ", "\t") and line.strip():
            current["text"] += " " + line.strip()
        else:
            current = None
    diff = None
    if since and COMMIT.fullmatch(since):
        diff = git(log.resolve().parent, "diff", "--no-color", "--no-ext-diff", "--unified=0", since, "--", "log.md")
    if diff is not None:
        added = {line[1:] for line in diff.split("\n") if line.startswith("+") and not line.startswith("+++")}
        chosen = [b for b in bullets if b["line"] in added]
    else:
        chosen = [b for b in bullets if b["day"] == first_day]
    findings: list[str] = []
    for b in chosen:
        if b["kind"] == "Removal":
            continue
        path, _ = bullet_target(b["text"], bundle)
        if path is not None:
            if path.is_file():
                continue
            which = "the retired concept" if b["kind"] == "Deprecation" else "the concept it names"
            what = f"links {path}, which the bundle lacks - link {which}, or log its removal"
        else:
            if starts_with_title(b["text"], titles):
                continue
            what = (
                f"names no concept the bundle holds: {' '.join(b['text'].split())[:60]} - "
                "start it with the concept's title, or link the concept"
            )
        if any(bullet_names(r, bundle) & bullet_names(b, bundle) for r in bullets if r["kind"] == "Removal" and r["day"] >= b["day"]):
            continue
        findings.append(f"{log}: {b['kind']} bullet under {b['day']} {what}")
    return findings


def index_bullets(index: Path, cache: dict[Path, dict[str, tuple[str, str]]]) -> dict[str, tuple[str, str]]:
    """The bullets of one index.md, as link -> (title, description), each with its whitespace collapsed."""
    if index not in cache:
        found: dict[str, tuple[str, str]] = {}
        if index.is_file():
            text = index.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
            for line in text.split("\n"):
                m = INDEX_BULLET.match(line)
                if m:
                    found[m.group(2)] = (" ".join(m.group(1).split()), " ".join(m.group(3).split()))
        cache[index] = found
    return cache[index]


def check_file(
    path: Path,
    bundle: Path,
    ids: dict[str, list[Path]],
    entries: dict[Path, tuple[str, str]],
    titles: set[str],
) -> list[str]:
    findings: list[str] = []
    raw = path.read_bytes()
    if raw.startswith(b"\xef\xbb\xbf"):
        findings.append(f"{path}: starts with a byte order mark - save as UTF-8 without BOM")
        raw = raw[3:]
    decoded = raw.decode("utf-8", errors="replace")
    text = decoded.replace("\r\n", "\n").replace("\r", "\n")
    # The toolkit reads a bare carriage return as a line break, and the gates
    # do not, so rule 10 reads it before this script reads it as the toolkit does.
    block = decoded.split("---", 2)
    if len(block) == 3 and "\r" in block[1].replace("\r\n", ""):
        findings.append(f"{path}: frontmatter uses a bare carriage return - write it plainly, so a line reader reads what a parser reads")

    # LOKF section 5 also reads a block after blank lines, and ends it at
    # `---` with spaces or tabs after it. The line readers here read neither.
    lines = text.split("\n")
    lead = next((i for i, line in enumerate(lines) if line.strip()), 0)
    if LOKF_DELIMITER.fullmatch(lines[lead]):
        if lead:
            findings.append(f"{path}: blank lines stand before the frontmatter block - LOKF reads past them and the line readers here do not; delete them")
            return findings
        if any(lines[i] != "---" for i in [i for i, line in enumerate(lines) if LOKF_DELIMITER.fullmatch(line)][:2]):
            findings.append(f"{path}: a frontmatter delimiter has spaces or tabs after '---' - LOKF ends the block there and the line readers here do not; delete them")
            return findings
    split = split_frontmatter(text)
    if split is None:
        findings.append(
            f"{path}: no closed frontmatter block - a concept starts with '---' and closes it before the body"
        )
        return findings
    fm_text, body = split
    if "---" in fm_text:
        findings.append(f"{path}: frontmatter holds '---' - check the block ends where you mean it to, and write the value another way")

    try:
        frontmatter = yaml.safe_load(fm_text)
    except yaml.YAMLError as exc:
        problem = getattr(exc, "problem", None) or " ".join(str(exc).split())
        mark = getattr(exc, "problem_mark", None)
        where = f" at line {mark.line + 2}" if mark is not None else ""
        findings.append(f"{path}: frontmatter is not valid YAML - {problem}{where}")
        return findings
    if not isinstance(frontmatter, dict):
        findings.append(f"{path}: frontmatter is not a mapping")
        return findings

    # 10. plain spellings of the fields that line readers read.
    for what in plain_spellings(fm_text):
        findings.append(f"{path}: frontmatter uses {what} - write it plainly, so a line reader reads what a parser reads")

    # 2. every `at:` a quoted time in UTC_TIME's shape. Unquoted, YAML
    #    resolves it to a datetime, a date or a number. The finding prints
    #    the time as JSON writes it, so it stays on one line and shows a
    #    character no reader would see. The fix respells the same moment,
    #    since a new time from the clock would re-date the event.
    for where, value in find_odd_at(frontmatter, ""):
        if isinstance(value, str):
            findings.append(
                f"{path}: timestamp {json.dumps(value[:40])} at {where} is not a UTC time to the second, such as "
                '"2026-09-08T14:00:00Z" - write the same moment in that shape, in quotes'
            )
        else:
            findings.append(f"{path}: unquoted timestamp at {where}")
    #    A `refuted` event with no time is current whatever edit follows, so
    #    no fix of the concept would end it.
    for i, event in listed(frontmatter, "refuted"):
        if "at" not in event:
            findings.append(f"{path}: refuted[{i}] gives no at - no edit ends a refutation with no time, so write when it was made")

    # 3. verified is a list, so a writer appends an event without converting
    #    the field first. It carries at most one process:ktl-librarian event.
    verified = frontmatter.get("verified")
    if isinstance(verified, dict):
        findings.append(f"{path}: verified is a bare mapping - write a one-item list")
        events = [verified]
    elif isinstance(verified, list):
        events = [item for item in verified if isinstance(item, dict)]
    else:
        events = []
    librarian_events = [e for e in events if e.get("by") == "process:ktl-librarian"]
    if len(librarian_events) > 1:
        findings.append(
            f"{path}: {len(librarian_events)} process:ktl-librarian events - "
            "the librarian replaces its own, never stacks"
        )

    # 4. a bullet under `## Open questions` is `- YYYY-MM-DD, <actor>: ...`.
    in_section = False
    for line in body.split("\n"):
        if line == "## Open questions":
            in_section = True
            continue
        if in_section and line.startswith("#"):
            in_section = False
        if in_section and line.startswith("- ") and not OPEN_QUESTION.match(line):
            findings.append(f"{path}: open question not '- YYYY-MM-DD, <actor>: ...': {line[:60]}")

    # 18. each exclusion says why the material was left out, since a blank
    #     reason leaves a reviewer nothing to check. No material is both a
    #     source and an exclusion of one concept: the toolkit only warns of
    #     that, and this gate fails it.
    used = {same_material(s.get("resource")) for _, s in listed(frontmatter, "sources")}
    for i, exclusion in listed(frontmatter, "exclusions"):
        reason = exclusion.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            findings.append(f"{path}: exclusions[{i}] gives no reason - say in a sentence why the material was left out")
        key = same_material(exclusion.get("resource"))
        if key is not None and key in used:
            findings.append(
                f"{path}: exclusions[{i}].resource {json.dumps(exclusion.get('resource'))} is also one of its sources - "
                "a concept cannot derive from a material and leave it out; keep one"
            )

    # 7. one file per id: collected here, reported once every file is read.
    concept_id = frontmatter.get("id")
    if isinstance(concept_id, str) and concept_id:
        ids.setdefault(concept_id, []).append(path)

    # 12. the catalogue entry: collected here, compared with the index
    #     bullets once every file is read.
    title, description = frontmatter.get("title"), frontmatter.get("description")
    if isinstance(title, str) and isinstance(description, str):
        entries[path] = (" ".join(title.split()), " ".join(description.split()))
    if isinstance(title, str):
        titles.add(" ".join(title.split()))  # for rule 17

    # 13. an edit since a person's confirmation restamps `generated`.
    finding = unstamped_edit(path, frontmatter, body, bundle)
    if finding:
        findings.append(finding)

    # 15. a `resource` or a `sources` entry, which the librarian's refresh and
    #     the coverage count follow: a concept with neither can be neither
    #     re-verified nor counted.
    resource, sources = frontmatter.get("resource"), frontmatter.get("sources")
    has_resource = isinstance(resource, str) and bool(resource.strip())
    has_sources = isinstance(sources, dict) or (isinstance(sources, list) and bool(sources))
    if not has_resource and not has_sources:
        findings.append(
            f"{path}: neither resource nor sources names where it came from - "
            "name the source of truth it was derived from, as resource or as a sources entry"
        )

    # 16. each footnote joins a claim to a `sources` entry by its id.
    findings.extend(footnotes(path, frontmatter, body))

    return findings


def main(argv: list[str]) -> int:
    args, since, head = argv[1:], "", "HEAD"
    if len(args) == 5 and args[1] == "--since" and args[3] == "--head":
        args, since, head = args[:1], args[2], args[4]
    elif len(args) == 3 and args[1] == "--since":
        args, since = args[:1], args[2]
    if len(args) != 1:
        print("usage: knowledge-conventions.py <bundle-dir> [--since <commit> [--head <commit>]]", file=sys.stderr)
        return 2
    bundle = Path(args[0])
    if not bundle.is_dir():
        print(f"no bundle directory at {bundle}", file=sys.stderr)
        return 2

    findings: list[str] = []
    ids: dict[str, list[Path]] = {}
    entries: dict[Path, tuple[str, str]] = {}
    titles: set[str] = set()
    # 9. the toolkit reads a link as the file it points at, and the gates read
    #    it as the path it names, so its events would go unseen.
    for path in sorted(bundle.rglob("*")):
        if path.is_symlink() and not hidden(path, bundle):
            findings.append(f"{path}: is a symbolic link - a concept is a file of its own, which the gates can read")
    # A folder whose name ends in .md is no concept.
    for path in sorted(bundle.rglob("*.md")):
        if path.is_symlink() or not path.is_file():
            continue
        if hidden(path, bundle) or reserved(path, bundle):
            continue
        findings.extend(check_file(path, bundle, ids, entries, titles))

    # 12. an index bullet that names a concept says what the concept says.
    #     ktl-docent chooses what to open from the bullets alone, so a bullet
    #     left behind by an edit hides the concept it names. knowledge-apply.sh
    #     keeps them equal for every concept it writes.
    cache: dict[Path, dict[str, tuple[str, str]]] = {}
    for path, entry in entries.items():
        places = {path.parent / "index.md": path.name, bundle / "index.md": path.relative_to(bundle).as_posix()}
        for index, link in places.items():
            bullet = index_bullets(index, cache).get(link)
            if bullet is not None and bullet != entry:
                findings.append(
                    f"{path}: its bullet in {index} does not match its title and description - "
                    "a reindex operation through knowledge-apply.sh re-derives it"
                )

    for concept_id, paths in ids.items():
        if len(paths) > 1:
            files = "".join(f"{p} " for p in paths)
            findings.append(
                f"id {concept_id} is declared by more than one file: {files}- "
                "a sync conflict copy or a pasted duplicate; keep one"
            )

    # 14. only with a base, which the registrar's gate sets to the pull
    #     request's: on a branch's whole history a squash merge folds an edit
    #     and a later confirmation into one commit.
    if since:
        findings.extend(verdict_edits(bundle, since, head))

    # 17. logged writes, read since the base when one is given.
    findings.extend(logged_writes(bundle, titles, since))

    for line in findings:
        print(line)
    if findings:
        return 1
    print(f"OK - {bundle} keeps the frontmatter conventions lokf validate cannot check")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
