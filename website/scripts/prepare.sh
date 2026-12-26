#!/usr/bin/env bash
# Writes what Hugo cannot work out for itself into generated/, which is never
# committed: the four files `lokf export` writes, the pages gen-doc writes for
# a LinkML schema, and the trust labels and health line knowledge-report.sh
# prints. It also writes the repository's tags, and the data as SQLite
# databases, and copies the exhibit's pages. Hugo reads everything else from
# the repository through the mounts in hugo.toml.
#
# Any step that fails stops the build: a site with no labels would show every
# concept as unchecked.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/.." && pwd)
out="$here/generated"
# The site's own tools, as build.sh runs them, for the two checks below.
# uv-env.sh installs them, from a package mirror where uv reads one.
mode=$(bash "$here/scripts/uv-env.sh" "$here")
tool=(uv run --project "$here" "$mode" --quiet)
# site.toml's values, read by a TOML parser as Hugo reads them, one
# `name=value` line each. A file the parser refuses stops the build here.
site=$("${tool[@]}" python -I "$here/scripts/site-values.py" "$here/site.toml")
value() { sed -n "s/^$1=//p" <<<"$site"; }
repo_url=$(value repo)
[ -n "$repo_url" ] || { echo "prepare.sh: site.toml has no repo = \"...\" line under [params]" >&2; exit 1; }
[ -f "$root/.lokf/knowledge/index.md" ] || { echo "prepare.sh: no .lokf/knowledge/index.md under $root; the ktl-sidecar skill installs the bundle" >&2; exit 1; }
# The commit of the build, or the branch where the folder is not under git.
branch=$(value branch)
ref=$(git -C "$root" rev-parse HEAD 2>/dev/null || echo "${branch:-main}")
# site.toml's source: the folder the README, SPEC.md, docs/, the changelog
# and .assets/ come from, by the mounts in generated/source.toml. Its linkml:
# the folder whose src/<name>/schema/ holds the schema.
source=$(value source); source=${source%/}
linkml=$(value linkml); linkml=${linkml%/}
src_root="$root${source:+/$source}"
# The repository's folders that Hugo serves from the disk as they are,
# whether git tracks a file or not.
served=("$src_root/.assets" "$src_root/docs" "$root/.lokf/knowledge")
# Everything the site reads from the disk as it is, by its path from the
# repository's root: those folders, the other sources of hugo.toml's mounts,
# the site's own folders and settings, and generated/, which the steps below
# fill.
web=${here##*/}
disk=("./${source:+$source/}.assets" "./${source:+$source/}docs" "./${source:+$source/}README.md" "./${source:+$source/}SPEC.md" "./${source:+$source/}CHANGELOG.md"
  ./.lokf/knowledge ./.lokf/ingest.lock.yaml ./.github/workflows/knowledge-federation.yaml
  "./$web/content" "./$web/layouts" "./$web/assets" "./$web/static" "./$web/data" "./$web/i18n" "./$web/hugo.toml" "./$web/site.toml" "./$web/generated")
# Each file there with a checksum of what it holds, and each link with a
# checksum of where it leads. It needs no git, and it sees a file that git
# ignores, or that was already changed, written again.
seen() {
  # shellcheck disable=SC2016 # the inner sh's own $link, not this shell's
  (cd "$root" && find "${disk[@]}" \( -type f -exec cksum {} + \) -o \( -type l -exec sh -c 'for link do printf "%s %s\n" "$(readlink "$link" | cksum)" "$link"; done' sh {} + \)) 2>/dev/null | LC_ALL=C sort || :
}
# Stop when a build, which $1 names, added, changed or removed a file the
# site reads since $2, what seen() printed before it ran: the site would
# publish the change unchecked.
unwritten() {
  local wrote count
  wrote=$(LC_ALL=C comm -3 <(printf '%s\n' "$2") <(seen) | sed -e $'s/^\t//' -e '/^$/d' | cut -d' ' -f3- | sed 's#^\./##' | LC_ALL=C sort -u)
  [ -n "$wrote" ] || return 0
  echo "prepare.sh: $1 changed what the site reads from the disk, so the site would publish these files unchecked:" >&2
  head -n 5 <<<"$wrote" | sed 's/^/  /' >&2
  count=$(wc -l <<<"$wrote")
  [ "$count" -le 5 ] || echo "  and $((count - 5)) more" >&2
  echo "prepare.sh: have the build write outside ${source:+$source/}docs/, ${source:+$source/}.assets/, .lokf/knowledge/ and $web/, or commit the files it writes" >&2
  exit 1
}

rm -rf "$out"
mkdir -p "$out/knowledge"

# The exhibit the home page leads with: finished pages of the repository's
# own, found by their card, a file named exhibit.json. site.toml's exhibit
# names the card where there are several, and "none" leaves it out. The build
# command of the card site.toml names runs in the card's folder when its
# pages are not there. exhibit.py stops on a found card that needs one, since
# a card in a vendored folder could run any command. The build stops when
# the command changes a file the site reads from the disk, since the site
# would publish the change.
exhibit=$(value exhibit)
card=
if [ "$exhibit" != none ]; then
  found=$("${tool[@]}" python -I "$here/scripts/exhibit.py" find "$root" "$(basename "$here")" "$exhibit")
  card=$(sed -n 's/^card=//p' <<<"$found")
  build=$(sed -n 's/^build=//p' <<<"$found")
  if [ -n "$build" ]; then
    before=$(seen)
    echo "prepare.sh: building the exhibit of $card with \`$build\`"
    (cd "$root/$(dirname "$card")" && bash -c "$build")
    unwritten "the exhibit's build for $card" "$before"
  fi
fi

# Stop on an SVG that could run a script on the site's address.
"${tool[@]}" python -I "$here/scripts/check-svg.py" "${served[@]}" "$here/static"

# hugo.toml's mounts with the README, SPEC.md, docs/, the changelog and
# .assets/ read from the source folder. build.sh reads this file last, and
# Hugo then takes its mounts in place of hugo.toml's.
if [ -n "$source" ]; then
  [ -d "$src_root" ] || { echo "prepare.sh: site.toml's source names $source, which is no folder" >&2; exit 1; }
  sed -n '/^\[\[module\.mounts\]\]/,$p' "$here/hugo.toml" | sed \
    -e "s#^source = \"\.\./README\.md\"#source = \"../$source/README.md\"#" \
    -e "s#^source = \"\.\./SPEC\.md\"#source = \"../$source/SPEC.md\"#" \
    -e "s#^source = \"\.\./docs\"#source = \"../$source/docs\"#" \
    -e "s#^source = \"\.\./CHANGELOG\.md\"#source = \"../$source/CHANGELOG.md\"#" \
    -e "s#^source = \"\.\./\.assets\"#source = \"../$source/.assets\"#" >"$out/source.toml"
fi

# The exhibit's pages, which the card found above names.
if [ -n "$card" ]; then
  "${tool[@]}" python -I "$here/scripts/exhibit.py" copy "$root" "$card" "$out"
fi

# The bundle's own tools: lokf, and the LinkML it is built on, installed as
# the site's own are.
mode=$(bash "$here/scripts/uv-env.sh" "$root/.lokf")
lokf=(uv run --project "$root/.lokf" "$mode" --quiet)

# The domain vocabulary the sidecar's justfile names, so the export carries
# its classes as `just lokf-convert` does. lokf-export.py runs `lokf export`
# with the root's diataxis.md read as no concept.
schema=$(sed -n 's/^schema := "\(.*\)"$/\1/p' "$root/.lokf/justfile" 2>/dev/null || true)
"${lokf[@]}" python -I "$here/scripts/lokf-export.py" ${schema:+--schema "$root/.lokf/$schema"} "$root/.lokf/knowledge" \
  --out-dir "$out/knowledge" \
  --source-base "$repo_url/blob/$ref/.lokf/knowledge"

# The overview's diagram, smaller than the 40,000 characters the overview
# draws: the entity-relationship diagram, else the same without attributes,
# else the class hierarchy. A schema whose root class owns every relation
# repeats them on each class, so its relation diagram outgrows the limit.
diagram() {
  local drawn
  for flags in "" --exclude-attributes; do
    # shellcheck disable=SC2086 # flags is one word or none
    drawn=$("${lokf[@]}" gen-erdiagram --format mermaid $flags "$1")
    if [ ${#drawn} -lt 40000 ]; then printf '%s\n' "$drawn"; return; fi
  done
  "${lokf[@]}" python - "$1" <<'PY'
import sys
from linkml_runtime import SchemaView
view = SchemaView(sys.argv[1])
classes = view.all_classes()
ids = {name: f"c{n}" for n, name in enumerate(classes)}
print("---\ntitle: Class hierarchy\n---\nclassDiagram\n  direction LR")
for name, c in classes.items():
    label = name.replace('"', "#quot;")
    print(f'  class {ids[name]}["{label}"]')
    if c.abstract or c.mixin:
        print(f"  <<{'abstract' if c.abstract else 'mixin'}>> {ids[name]}")
for name, c in classes.items():
    if c.is_a in ids:
        print(f"  {ids[c.is_a]} <|-- {ids[name]}")
    for mixin in c.mixins:
        if mixin in ids:
            print(f"  {ids[mixin]} <|.. {ids[name]}")
PY
}

# The schema: the file site.toml's schema names, or else a LinkML project's
# src/<name>/schema/<name>.yaml, in site.toml's linkml folder first, then at
# the root, then in the .linkml/ sidecar. gen-doc writes a page per class,
# slot, enumeration and type, each kind in a folder of its own, and
# gen-erdiagram writes the diagram the overview shows. The schema file is
# copied beside them, and source.txt holds its path in the repository, or
# the pkg: name of one inside a package.
gendoc() {
  # gen-doc prints a stray "None" when it ends.
  "${lokf[@]}" gen-doc --subfolder-type-separation --index-name _index -d "$out/schema" "$1" >/dev/null
  diagram "$1" >"$out/schema/diagram.mmd"
  # Each local file it imports in turn goes beside it at the same relative
  # path, so the served copy loads as the repository's does. An import from
  # outside the schema's folder, or one named by a prefix, is not served.
  "${lokf[@]}" python - "$1" "$out/schema" <<'PY'
import shutil, sys
from pathlib import Path
import yaml
top, out = Path(sys.argv[1]).resolve(), Path(sys.argv[2])
todo, seen = [top], set()
while todo:
    f = todo.pop()
    if f in seen or not f.is_file() or not f.is_relative_to(top.parent):
        continue
    seen.add(f)
    (out / f.relative_to(top.parent)).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(f, out / f.relative_to(top.parent))
    for name in (yaml.safe_load(f.read_text(encoding="utf-8")) or {}).get("imports") or []:
        if isinstance(name, str) and ":" not in name:
            todo.append((f.parent / f"{name}.yaml").resolve())
PY
}
# site.toml's schema is a path from the root, or pkg:<package>/<path> for a
# schema inside a package that the environment of the uv project
# schemaProject names holds. The package is found, never imported.
# shown is the schema's file when the repository holds it.
shown=
named=$(value schema)
if [ -n "$named" ]; then
  case "$named" in
    pkg:*)
      project=$(value schemaProject)
      model=$(uv run --project "$root/${project:-.}" --frozen --quiet python -I -c '
import importlib.util, pathlib, sys
package, _, inner = sys.argv[1][4:].partition("/")
spec = importlib.util.find_spec(package)
if spec is None or not spec.submodule_search_locations:
    sys.exit(f"prepare.sh: site.toml names the schema {sys.argv[1]}, and the environment of {sys.argv[2]} holds no package {package}")
print(pathlib.Path(list(spec.submodule_search_locations)[0], inner))' "$named" "${project:-the root}") ;;
    *) model="$root/$named"; shown=$model ;;
  esac
  [ -f "$model" ] || { echo "prepare.sh: site.toml names the schema $named, which is no file" >&2; exit 1; }
  gendoc "$model"
  echo "$named" >"$out/schema/source.txt"
fi
for model in ${linkml:+"$root/$linkml"/src/*/schema/*.yaml} "$root"/src/*/schema/*.yaml "$root"/.linkml/src/*/schema/*.yaml; do
  [ ! -d "$out/schema" ] || break
  name=$(basename "$model" .yaml)
  [ -f "$model" ] && [ "$(basename "${model%/schema/*}")" = "$name" ] || continue
  gendoc "$model"
  shown=$model
  echo "${model#"$root/"}" >"$out/schema/source.txt"
done

# With no schema of its own, the repository still has the one its bundle is
# written in: the domain vocabulary in .lokf/schema/catalogue.yaml, on a host
# whose bundle federates others, or in domain.yaml, the name that file had
# before, or else LOKF core, the copy in .lokf/schema/ that a domain
# vocabulary imports, or else the one in the lokf package the sidecar
# installs. core.txt holds LOKF core's version, and source.txt the path of
# the file shown, when the repository has it.
if [ ! -d "$out/schema" ]; then
  core="$root/.lokf/schema/lokf.yaml"
  for model in "$root/.lokf/schema/catalogue.yaml" "$root/.lokf/schema/domain.yaml" "$core"; do
    [ -f "$model" ] || continue
    gendoc "$model"
    echo "${model#"$root/"}" >"$out/schema/source.txt"
    break
  done
  if [ ! -d "$out/schema" ]; then
    gendoc "$("${lokf[@]}" python -c 'import lokf, pathlib; print(next(pathlib.Path(lokf.__file__).parent.rglob("lokf.yaml")))')"
  fi
  if [ -f "$core" ]; then
    sed -n 's/^version: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$core" | head -1 >"$out/schema/core.txt"
  else
    "${lokf[@]}" python -c 'import importlib.metadata; print(importlib.metadata.version("lokf"))' >"$out/schema/core.txt"
  fi
fi

# The data, served under browse/ as SQLite databases, each with a page that
# shows its tables. site.toml's browse names a folder of databases, and its
# browseBuild command writes them when the folder holds none. With no browse,
# the databases are those directly in data/, and data-db.py makes one more of
# the files of each folder of data/. Whatever browse names, data-db.py makes
# a database of the examples and one of the counter-examples of the schema
# shown, where a LinkML project of the repository holds it. `browse = "none"`
# serves no data. The databases' Datasette metadata is served as
# metadata.json without the plugins' settings, which no page reads and which
# can hold a credential. Nothing else in a folder is served.
browse=$(value browse); browse=${browse%/}
build=$(value browseBuild)
if [ "$browse" != none ]; then
  databases() { find "$root/$1" -maxdepth 1 -type f \( -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) 2>/dev/null; }
  folder=$browse
  if [ -n "$browse" ]; then
    if [ -z "$(databases "$browse")" ]; then
      [ -n "$build" ] || { echo "prepare.sh: site.toml's browse names $browse, which holds no database, and no browseBuild writes it" >&2; exit 1; }
      echo "prepare.sh: building $browse with \`$build\`"
      before=$(seen)
      (cd "$root" && bash -c "$build")
      unwritten "\`$build\`" "$before"
      [ -n "$(databases "$browse")" ] || { echo "prepare.sh: \`$build\` ran, but $browse still holds no database; set browse to the folder it writes" >&2; exit 1; }
    fi
  elif [ -n "$(databases data)" ]; then
    folder=data
  fi
  # The folders data-db.py reads: data/, and the tests/data of the LinkML
  # project the schema shown is in, the one that holds src/<name>/schema/.
  made="$out/browse-made"
  sources=()
  if [ -n "$shown" ]; then
    if [ -z "$browse" ] && [ -d "$root/data" ]; then sources+=("data=data"); fi
    case "$shown" in
      */src/*/schema/*.yaml)
        tests="${shown%/src/*/schema/*.yaml}/tests/data"
        tests=${tests#"$root/"}
        if [ -d "$root/$tests/valid" ]; then sources+=("examples=$tests/valid"); fi
        if [ -d "$root/$tests/invalid" ]; then sources+=("counter-examples=$tests/invalid"); fi ;;
    esac
  fi
  # A database the site makes by itself is an extra: when data-db.py stops,
  # the site is built without it.
  if [ ${#sources[@]} -gt 0 ]; then
    "${lokf[@]}" python -I "$here/scripts/data-db.py" "$shown" "$root" "$made" "$repo_url/tree/$ref" "${sources[@]}" ||
      { echo "prepare.sh: data-db.py stopped, so the site serves no database of the schema's examples or of the files in data/" >&2; rm -rf "$made"; }
  fi
  if [ -n "$folder" ] || [ -f "$made/listing.json" ]; then
    mkdir -p "$out/browse"
    "${lokf[@]}" python - "$root" "$folder" "$out" "$build" "$made" <<'PY'
import json, re, shutil, sqlite3, sys
from pathlib import Path
from urllib.parse import quote
import yaml

root, named, out, build, made = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), sys.argv[4], Path(sys.argv[5])
# The repository's own databases, copied as they are.
folder = root / named
names = sorted(p.name for p in folder.iterdir() if p.is_file()) if named else []
files = [n for n in names if n.endswith((".sqlite", ".sqlite3", ".db"))]
for name in files:
    for journal in (f"{name}-wal", f"{name}-journal"):
        if (folder / journal).is_file() and (folder / journal).stat().st_size > 0:
            sys.exit(f"prepare.sh: {folder / journal} is not empty: a write to {name} is unfinished or still open, so a copy could be torn")
    shutil.copyfile(folder / name, out / "browse" / name)
found = [n for n in names if n in ("metadata.yaml", "metadata.yml", "metadata.json")]
if len(found) > 1:
    sys.exit(f"prepare.sh: {folder} holds {' and '.join(found)}, and Datasette reads one: keep one")
metadata = None
if found:
    metadata = yaml.safe_load((folder / found[0]).read_text(encoding="utf-8")) or {}
    def bare(part):
        return {k: v for k, v in part.items() if k != "plugins"} if isinstance(part, dict) else part
    metadata = bare(metadata)
    if isinstance(metadata.get("databases"), dict):
        metadata["databases"] = {name: bare(db) for name, db in metadata["databases"].items()}
        for db in metadata["databases"].values():
            if isinstance(db, dict) and isinstance(db.get("tables"), dict):
                db["tables"] = {name: bare(table) for name, table in db["tables"].items()}
# The databases data-db.py made, each with the metadata it wrote. One the
# repository's own folder already names is left out.
listing = json.loads((made / "listing.json").read_text(encoding="utf-8")) if (made / "listing.json").is_file() else {}
mine = {name.rsplit(".", 1)[0].lower() for name in files}
extra = []
for entry in listing.get("databases", []):
    if entry["name"].lower() in mine:
        print(f"prepare.sh: {named} holds a database named {entry['name']}, so the site does not make its own of {entry['source']}", file=sys.stderr)
        continue
    shutil.move(made / entry["file"], out / "browse" / entry["file"])
    extra.append(entry)
if extra:
    metadata = metadata if isinstance(metadata, dict) else {}
    held = metadata.get("databases")
    metadata["databases"] = {**(held if isinstance(held, dict) else {}), **{entry["name"]: listing["metadata"][entry["name"]] for entry in extra}}
if metadata is not None:
    (out / "browse" / "metadata.json").write_text(json.dumps(metadata) + "\n", encoding="utf-8")

def tables(path):
    """The names of the database's tables and views, or none for a file SQLite cannot read."""
    try:
        db = sqlite3.connect(f"file:{quote(str(path))}?mode=ro&immutable=1", uri=True)
        try:
            return [row[0] for row in db.execute("select name from sqlite_master where type in ('table', 'view') and name not like 'sqlite_%' order by name")]
        finally:
            db.close()
    except sqlite3.Error:
        return []

listed, pages = [], set()
for name, entry in [*((name, None) for name in files), *((entry["file"], entry) for entry in extra)]:
    stem = name.rsplit(".", 1)[0]
    about = ((metadata or {}).get("databases") or {}).get(stem)
    about = about if isinstance(about, dict) else {}
    size = (out / "browse" / name).stat().st_size
    # The database's page is named after its file, in the letters an address
    # takes, and by a number too where two files would share the name.
    base = re.sub(r"[^a-z0-9]+", "-", stem.lower()).strip("-") or "database"
    page = next(page for page in (base, *(f"{base}-{n}" for n in range(2, len(files) + len(extra) + 2))) if page not in pages)
    pages.add(page)
    # Where the data is from and its licence, as the metadata says of this
    # database, else of them all. What the repository's metadata says of them
    # all is not said of a database the site made.
    said = {key: str(about.get(key) or (not entry and (metadata or {}).get(key)) or "") for key in ("source", "source_url", "license", "license_url")}
    listed.append({"file": name, "name": stem, "page": page, "kind": entry["kind"] if entry else "database", "title": str(about.get("title") or stem),
                   "description": str(about.get("description") or ""), "tables": tables(out / "browse" / name),
                   "bytes": size, "size": f"{size / 1e6:.1f} MB" if size >= 1e6 else f"{max(1, round(size / 1e3))} kB",
                   **said, "source": said["source"] or said["source_url"], "license": said["license"] or said["license_url"]})
if listed:
    (out / "browse.json").write_text(json.dumps({"databases": listed, "metadata": metadata is not None, "build": build if files else "", "left": listing.get("left", [])}) + "\n", encoding="utf-8")
else:
    shutil.rmtree(out / "browse")
PY
  fi
  rm -rf "$made"
fi

report="$root/.lokf/scripts/knowledge-report.sh"
bash "$report" --root "$root" labels >"$out/labels.txt"
bash "$report" --root "$root" health >"$out/health.txt"
git -C "$root" tag --list >"$out/tags.txt" 2>/dev/null || : >"$out/tags.txt"

echo "prepare.sh: wrote $(find "$out/knowledge" -type f | wc -l) export files and $(wc -l <"$out/labels.txt") labels to $out"
