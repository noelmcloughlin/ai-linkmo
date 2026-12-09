"""Write a repository's data files as SQLite databases for the site.

    python scripts/data-db.py <schema> <root> <out> <url> <kind>=<folder> ...

Each <folder> is a path from <root>, the repository's root, and <kind> says
what its files are:

- examples: a LinkML project's tests/data/valid, the examples that conform
  to the schema. Each file is an example of the class its name begins with,
  up to the first hyphen, and is YAML or JSON, as linkml-run-examples reads
  them.
- counter-examples: its tests/data/invalid, the files made to break the
  schema, named the same way.
- data: the repository's data/. The files directly in it make one database,
  and each folder in it another, with the files of its own folders. A file
  is an object of the class its name begins with, or of the class it names
  in a type designator, or else of the first class LinkML's validator passes
  it as, of those whose slots hold all its keys.

A folder with a file becomes a database in <out>: a table of its files, with
what LinkML's validator found in each, and a table for each class, with a
row for each object of the class in the files, the file's own and each one
inlined in it. A value that is a list or an object is kept as JSON text, so
a row shows what its file holds. A folder whose files are larger together
than LIMIT makes no database, since a reader's browser holds a whole
database in memory. <out>/listing.json names each database with its title,
its description, its tables and the metadata the site's pages read, and each
folder left out for its size. A folder of data/ with no object of a class of
the schema makes no database either. <url> is the address of <root> on the forge.
"""

import json
import logging
import re
import sqlite3
import sys
from datetime import date, datetime, time
from pathlib import Path

import yaml
from linkml.validator import Validator
from linkml.validator.plugins import JsonschemaValidationPlugin
from linkml_runtime import SchemaView

# The most bytes of files one database is made from.
LIMIT = 25_000_000
# The most classes a file with no class in its name is checked against.
TRIES = 4

schema_file, root, out, url = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4].rstrip("/")
logging.disable(logging.WARNING)
view = SchemaView(str(schema_file))
classes = view.all_classes()
title = view.schema.title or view.schema.name
# The schema as a sentence names it.
schema = title if title.lower().endswith("schema") else f"{title} schema"
# The closed-world check linkml-validate and linkml-run-examples run by default: a slot the class does not have is a problem.
validator = Validator(str(schema_file), validation_plugins=[JsonschemaValidationPlugin(closed=True)])

slots, designators, named, fits = {}, {}, {}, []


def slots_of(name):
    """The class's slots by the key a file gives each, in the schema's order."""
    if name not in slots:
        try:
            slots[name] = {slot.alias or slot.name: slot for slot in view.class_induced_slots(name)}
        except Exception:
            slots[name] = {}
    return slots[name]


def designator(name):
    """The key of the class's type designator, or None."""
    if name not in designators:
        try:
            slot = view.get_type_designator_slot(name)
        except Exception:
            slot = None
        designators[name] = slot and (slot.alias or slot.name)
    return designators[name]


def class_named(value):
    """The class a type designator names, by its name, its CURIE or its URI."""
    if value in classes:
        return value
    if not named:
        for name in classes:
            for expand in (False, True):
                try:
                    named.setdefault(view.get_uri(name, expand=expand), name)
                except Exception:
                    pass
    return named.get(value)


def actual(value, name):
    """The class of an object: the one its type designator names, when that is the expected class or one of its descendants."""
    said = value.get(designator(name)) if designator(name) else None
    found = class_named(said) if isinstance(said, str) else None
    return found if found and found in view.class_descendants(name) else name


def problems_of(value, name):
    try:
        return [result.message for result in validator.validate(value, name).results]
    except Exception as error:
        return [f"The validator stopped: {error}"]


def fitting(value):
    """The class a file with no class in its name is an object of, and what the validator found.

    The class its type designator names, or else the first the validator
    passes it as, of the classes whose slots hold all its keys, the one with
    the fewest slots more than the file has first.
    """
    keys = {str(key) for key in value}
    if not fits:
        for name, cls in classes.items():
            if not (cls.abstract or cls.mixin or cls.class_uri == "linkml:Any") and slots_of(name):
                fits.append((name, set(slots_of(name)), {key for key, slot in slots_of(name).items() if slot.required}, bool(cls.tree_root)))
    for name, _, _, _ in fits:
        said = value.get(designator(name)) if designator(name) else None
        found = class_named(said) if isinstance(said, str) else None
        if found:
            return found, problems_of(value, found)
    close = sorted((len(need - keys), not top, len(known - keys), name) for name, known, need, top in fits if keys and keys <= known)
    first = None
    for _, _, _, name in close[:TRIES]:
        found = problems_of(value, name)
        if not found:
            return name, []
        first = first or (name, found)
    return first or (None, ["No class of the schema has all the keys of this file."])


def pointer(key):
    return str(key).replace("~", "~0").replace("/", "~1")


def cell(value):
    """A value as SQLite holds it: text, a number, or JSON text for a list or an object."""
    if value is None or isinstance(value, str | float):
        return value
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return value if -(2**63) <= value < 2**63 else str(value)
    if isinstance(value, date | datetime | time):
        return value.isoformat()
    return json.dumps(value, ensure_ascii=False, default=str)


def walk(value, name, path, file, tables):
    """File an object, and each object inlined in it, as a row of its class's table."""
    if isinstance(value, list):
        for i, item in enumerate(value):
            walk(item, name, f"{path}/{i}", file, tables)
        return
    if not isinstance(value, dict):
        return
    name = actual(value, name)
    known, row, inner = slots_of(name), {}, []
    for key, item in value.items():
        key = str(key)
        row[key] = cell(item)
        slot = known.get(key)
        target = slot.range if slot and slot.range in classes and item is not None else None
        if not target or view.get_class(target).class_uri == "linkml:Any":
            continue
        at = f"{path}/{pointer(key)}"
        if isinstance(item, dict) and slot.multivalued:
            # A collection keyed by its objects' identifiers.
            key_slot = view.get_identifier_slot(target) or view.get_key_slot(target)
            ident = key_slot and (key_slot.alias or key_slot.name)
            others = [k for k in slots_of(target) if k != ident]
            for k, each in item.items():
                if isinstance(each, dict) or each is None:
                    each = dict(each or {})
                elif len(others) == 1:
                    each = {others[0]: each}
                else:
                    continue
                if ident:
                    each = {ident: k, **each}
                inner.append((each, target, f"{at}/{pointer(k)}"))
        else:
            inner.append((item, target, at))
    tables.setdefault(name, []).append((file, path or "/", row))
    for item, target, at in inner:
        walk(item, target, at, file, tables)


def quote(name):
    return '"' + name.replace('"', '""') + '"'


def plural(n, one, many):
    return one if n == 1 else many


def describe(kind, folder, table, n, bad):
    """What the site says of a database: whose files it holds, and whether they conform."""
    good, one = n - bad, n == 1
    checked = f"LinkML's validator checked {'it' if one else 'each one'} when this site was built"
    if kind == "examples":
        lead = f"{'One file' if one else f'{n} files'} in {folder}, {'an example' if one else 'each an example'} of the class its name begins with."
        if not bad:
            return f"{lead} {'It conforms' if one else 'They conform'} to the {schema}: {checked} and found no problem."
        if one:
            return f"{lead} It does not conform to the {schema}: {checked} and found a problem, as {table} says."
        return f"{lead} When this site was built, LinkML's validator checked each one against the {schema}: {good} {plural(good, 'conforms', 'conform')}, and {bad} {plural(bad, 'does', 'do')} not, as {table} says."
    if kind == "counter-examples":
        lead = f"{'One file' if one else f'{n} files'} in {folder}, {'made' if one else 'each made'} to break the {schema}."
        if not good:
            return f"{lead} {'It does not conform' if one else 'None conforms'} to it: {checked} and found a problem in {'it' if one else 'each'}, as {table} says."
        if one:
            return f"{lead} It conforms to it although made not to: {checked} and found no problem."
        return f"{lead} When this site was built, LinkML's validator checked each one against it: {bad} {plural(bad, 'does', 'do')} not conform, as {table} says, and {good} {plural(good, 'conforms', 'conform')} although made not to."
    lead = f"{'One file' if one else f'{n} files'} in {folder}."
    if not bad:
        return f"{lead} {'It conforms' if one else 'Each conforms'} to the {schema}, as an object of the class {table} names: {checked} and found no problem."
    if one:
        return f"{lead} It does not conform to the {schema}: {checked} and found a problem, as {table} says."
    return f"{lead} When this site was built, LinkML's validator checked each one against the {schema}, as an object of the class {table} names: {good} {plural(good, 'conforms', 'conform')}, and {bad} {plural(bad, 'does', 'do')} not."


def database(kind, folder, base, files, stem, heading):
    """A folder's files as a database. Returns its listing entry and its metadata."""
    tables, listed = {}, []
    for file in files:
        shown = file.relative_to(base).as_posix()
        name, problems = file.stem.split("-")[0], []
        try:
            text = file.read_text(encoding="utf-8")
            value = json.loads(text) if file.suffix == ".json" else yaml.safe_load(text)
        except (UnicodeDecodeError, ValueError, RecursionError, yaml.YAMLError) as error:
            problems.append(f"It cannot be read: {error}")
        else:
            if name in classes:
                problems += problems_of(value, name)
            elif kind != "data":
                problems.append(f"The schema has no class {name}.")
                name = None
            elif isinstance(value, dict):
                name, found = fitting(value)
                problems += found
            else:
                name = None
                problems.append("It does not hold one object.")
            if name:
                try:
                    walk(value, name, "", shown, tables)
                except RecursionError:
                    problems.append("Its objects are nested too deep to table.")
        listed.append((shown, name if name in classes else None, "no" if problems else "yes", "\n".join(problems) or None))

    if kind == "data" and not tables:
        print(f"data-db.py: no file in {folder} is an object of a class of the {schema}, so the site makes no database of it", file=sys.stderr)
        return None
    path = out / f"{stem}.sqlite"
    path.unlink(missing_ok=True)
    lower = {name.lower() for name in classes}
    files_table = next(n for n in ("files", "data_files", *(f"files_{i}" for i in range(2, 99))) if n not in lower)
    how = "The class the file's name begins with, which it is an example of." if kind != "data" else \
        "The class the file is an object of: the one its name begins with, the one it names itself, or the first the validator passed it as, of those whose slots hold all its keys."
    about = {files_table: {"description": f"Each file in {folder}, and what LinkML's validator found in it.", "sort": "file", "facets": ["class", "conforms"],
             "columns": {"file": f"The file's path in {folder}.", "class": how,
                         "conforms": "yes when LinkML's validator found no problem in the file, else no.", "problems": "What LinkML's validator found, a problem to a line."}}}
    db = sqlite3.connect(path)
    db.execute(f'create table {quote(files_table)} ("file" text primary key, "class" text, "conforms" text, "problems" text)')
    db.executemany(f"insert into {quote(files_table)} values (?, ?, ?, ?)", listed)
    for name in sorted(tables):
        rows = tables[name]
        keys = [k for k in slots_of(name) if any(k in row for _, _, row in rows)]
        keys += [k for k in dict.fromkeys(k for _, _, row in rows for k in row) if k not in keys]
        # SQLite reads a column's name without regard to case, so a second key of one name in another case takes a number.
        columns, taken = {}, {"_file", "_path"}
        for k in keys:
            column, n = k, 2
            while column.lower() in taken:
                column, n = f"{k}_{n}", n + 1
            columns[k] = column
            taken.add(column.lower())
        body = ", ".join(quote(columns[k]) for k in keys)
        db.execute(f'create table {quote(name)} ("_file" text references {quote(files_table)}("file"), "_path" text{", " + body if body else ""})')
        db.executemany(f"insert into {quote(name)} values ({', '.join('?' * (len(keys) + 2))})",
                       [(file, at, *(row.get(k) for k in keys)) for file, at, row in rows])
        known = slots_of(name)
        about[name] = {**({"description": classes[name].description} if classes[name].description else {}),
                       "columns": {"_file": "The file the object is in.",
                                   "_path": "Where the object is in its file, as a JSON pointer: / is the file's own object.",
                                   **{columns[k]: known[k].description for k in keys if k in known and known[k].description}}}
    db.commit()
    db.execute("vacuum")
    db.close()

    description = describe(kind, folder, f"the {files_table} table", len(listed), sum(1 for line in listed if line[2] == "no"))
    entry = {"file": path.name, "name": stem, "kind": kind, "title": heading, "description": description, "source": folder,
             "source_url": f"{url}/{folder}", "tables": [files_table, *sorted(tables)]}
    return entry, {"title": heading, "description": description, "source": folder, "source_url": entry["source_url"], "tables": about}


def readable(folder, deep, suffixes):
    """The folder's data files in the order of their paths, without a hidden file or folder's."""
    found = folder.rglob("*") if deep else folder.glob("*")
    return sorted(p for p in found if p.is_file() and p.suffix in suffixes and not any(part.startswith(".") for part in p.relative_to(folder).parts))


def slug(text):
    return re.sub(r"[^A-Za-z0-9._-]+", "-", text).strip("-.")


out.mkdir(parents=True, exist_ok=True)
listing = {"schema": title, "databases": [], "metadata": {}, "left": []}
todo = []
for source in sys.argv[5:]:
    kind, _, folder = source.partition("=")
    folder = folder.strip("/")
    base = root / folder
    if kind == "data":
        # Not the Datasette metadata of the databases beside it.
        own = [p for p in readable(base, False, (".yaml", ".yml", ".json")) if p.stem != "metadata"]
        todo.append((kind, folder, base, own, slug(folder), f"The files of {folder}"))
        for inner in sorted(p for p in base.glob("*") if p.is_dir() and not p.name.startswith(".")):
            todo.append((kind, f"{folder}/{inner.name}", inner, readable(inner, True, (".yaml", ".yml", ".json")), slug(f"{folder}-{inner.name}"), f"The files of {folder}/{inner.name}"))
    else:
        stem = f"{slug(view.schema.name) or 'schema'}-{kind}"
        todo.append((kind, folder, base, readable(base, False, (".yaml", ".json")), stem, "Examples of the schema" if kind == "examples" else "Counter-examples of the schema"))
for kind, folder, base, files, stem, heading in todo:
    if not files:
        continue
    size = sum(file.stat().st_size for file in files)
    if size > LIMIT:
        listing["left"].append({"folder": folder, "url": f"{url}/{folder}", "files": len(files), "size": f"{size / 1e6:.1f} MB"})
        print(f"data-db.py: {folder} holds {len(files)} files of {size / 1e6:.1f} MB together, more than the {LIMIT / 1e6:.0f} MB the site makes a database of; site.toml's browse serves a database made for it", file=sys.stderr)
        continue
    made = database(kind, folder, base, files, stem or "data", heading)
    if not made:
        continue
    entry, about = made
    listing["databases"].append(entry)
    listing["metadata"][entry["name"]] = about
(out / "listing.json").write_text(json.dumps(listing) + "\n", encoding="utf-8")
