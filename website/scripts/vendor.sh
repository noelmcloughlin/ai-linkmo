#!/usr/bin/env bash
# Writes assets/vendor/<file> for each library hugo.toml names under
# [params.vendor]: a file of an npm package, at the version hugo.toml names.
# build.sh runs it before Hugo. A library's file is <name>.js unless its
# `file` names it. A value site.toml gives a library wins, as it does in Hugo.
#
#   scripts/vendor.sh              every library
#   scripts/vendor.sh mermaid      one of them
#
# A file already there at the SHA-256 hugo.toml holds is kept, so npm runs
# only for one that is missing or of another version. npm fetches the package
# from the registry it reads with the repository's root as its project:
# npm_config_registry, or a registry line in the repository's .npmrc or the
# user's. A file is written only when its SHA-256 is the one hugo.toml holds.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/.." && pwd)
mode=$(bash "$here/scripts/uv-env.sh" "$here")
tool=(uv run --project "$here" "$mode" --quiet)
# name, package@version, path in the package, SHA-256 and file, one line each,
# for each library assets/vendor/ does not hold at its hash.
wanted=$("${tool[@]}" python -I - "$here" "$@" <<'PY'
import hashlib, pathlib, re, sys, tomllib
here = pathlib.Path(sys.argv[1])
vendor = {}
for config in ("hugo.toml", "site.toml"):
    if (here / config).is_file():
        with open(here / config, "rb") as file:
            for name, values in tomllib.load(file).get("params", {}).get("vendor", {}).items():
                vendor.setdefault(name, {}).update(values)
kept = here / "assets" / "vendor"
for name in sys.argv[2:] or sorted(vendor):
    if name not in vendor:
        sys.exit(f"vendor.sh: hugo.toml names no library {name}; it names {', '.join(sorted(vendor))}")
    package, path, sha = (str(vendor[name].get(key, "")) for key in ("npm", "path", "sha256"))
    if (not re.fullmatch(r"(?:@[a-z0-9._-]+/)?[a-z0-9._-]+@[0-9][A-Za-z0-9.+-]*", package)
            or not re.fullmatch(r"[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*", path) or ".." in path.split("/")
            or not re.fullmatch(r"[0-9a-f]{64}", sha)):
        sys.exit(f"vendor.sh: the library {name} needs npm = \"<package>@<version>\", the path of a file in that package, and its sha256, in hugo.toml or site.toml")
    file = vendor[name].get("file", f"{name}.js")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", file):
        sys.exit(f"vendor.sh: hugo.toml's file for {name} is not a plain file name")
    copy = kept / file
    if not (copy.is_file() and hashlib.sha256(copy.read_bytes()).hexdigest() == sha):
        print(name, package, path, sha, file)
PY
)
[ -n "$wanted" ] || exit 0
command -v npm >/dev/null 2>&1 || { echo "vendor.sh: npm not found; it fetches $(cut -d' ' -f2 <<<"$wanted" | sort -u | paste -sd' ' -) from the registry it reads" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/vendor.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$here/assets/vendor"
# --prefix makes the repository's root npm's project, so npm reads the .npmrc
# there. Without it npm takes the nearest folder above that holds a
# package.json or a node_modules, and that folder's .npmrc.
npm=(npm --prefix "$root")
while read -r _ package path sha file; do
  # One fetch of a package serves each of its files.
  pack=$work/${package//[^A-Za-z0-9._-]/-}
  if [ ! -d "$pack" ]; then
    mkdir "$pack"
    if ! "${npm[@]}" pack --loglevel error --ignore-scripts --pack-destination "$pack" "$package" >/dev/null 2>"$work/npm.log"; then
      # npm's own account of it, without the stack: a refused certificate, a login the registry wants, a version it lacks.
      grep -v -E -e '^npm error( [ }]|$)' -e 'A complete log of this run' "$work/npm.log" | sed 's/^/vendor.sh:   /' >&2 || true
      echo "vendor.sh: npm could not fetch $package from the registry it reads, $("${npm[@]}" config get registry 2>/dev/null | sed -E 's#(://)[^/@]*@#\1#')" >&2
      exit 1
    fi
  fi
  tar -xzf "$pack"/*.tgz -C "$pack" "package/$path" || { echo "vendor.sh: $package holds no $path" >&2; exit 1; }
  got=$("${tool[@]}" python -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$pack/package/$path")
  [ "$got" = "$sha" ] || { echo "vendor.sh: $package's $path has SHA-256 $got, not the $sha that hugo.toml names; no file is written" >&2; exit 1; }
  cp "$pack/package/$path" "$here/assets/vendor/$file"
  echo "vendor.sh: wrote assets/vendor/$file from $package"
done <<<"$wanted"
