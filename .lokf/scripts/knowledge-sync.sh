#!/usr/bin/env bash
# Sync this host's sidecar copies and skills pin to one release of Knowledge
# Trust Ladder (KTL), and leave the diff for a person to review.
#
# The host pins KTL's `ktl` package in .lokf/pyproject.toml ("ktl==X.Y.Z"),
# with its hashes in .lokf/uv.lock, and carries byte-identical copies of the
# templates under skills/ktl-sidecar/templates/. The scheduled librarian
# installs ktl-librarian from the locked package, so copies and pin move
# together. The script:
#   - sets the pin to the tag's version and runs `uv lock` against the host's
#     own index; a host with no pin, from before the sidecar had one, gets it
#     added at the tag's version;
#   - installs that package at the lock's hash, unbuilt, into a temporary
#     folder, and reads the manifest and templates there as data;
#   - raises the `requires-python` floor and the lokf and rust-just lines of
#     .lokf/pyproject.toml to the template's (the manifest's `pinned` rule),
#     keeping the host's own lines, and locks again;
#   - checks every file it will write, then copies each template the host
#     carries, adds one an `always` or `needs` line asks for, and lists the
#     rest for ktl-sidecar's Step 5;
#   - copies LOKF core, the lokf.yaml of the lokf release the lock pins,
#     over the host's copy in .lokf/schema/ (the manifest's `core` rule);
#   - points the no-Python link to LOKF's schema in .lokf/README.md at the
#     commit tagged with the lokf floor (the manifest's `floored` rule);
#   - reports local edits it overwrote, and host files no manifest line names;
#   - writes the changelog entry, which names the release in one sentence,
#     under "## [Unreleased]", "### Changed", in the changelog the host's
#     site shows, replacing what earlier syncs wrote there;
#   - runs the sidecar's checks on the result.
# It starts from a clean tree, on the current branch or a new one from
# origin's default branch, and leaves the diff for git to show. Where git
# shows none (no git, or a gitignored .lokf/), and with --in-place where
# the tree holds other changes, it writes the diff to a file instead. It
# edits the pin line and runs `uv lock` because `uv add` also writes an
# index named in UV_DEFAULT_INDEX into the file.
#
# The host's own copy runs, from a person or knowledge-sync.yaml. A manifest
# rule it does not know is reported for the run after the newer copy is
# merged. The workflow's steps are here too (--workflow), so a fix to a step
# reaches a host in its next sync pull request.
#
# Usage: knowledge-sync.sh [options] <tag>
#   <tag>             the release, as vMAJOR.MINOR.PATCH, or `latest` for the
#                     newest release the index has for the oldest Python the
#                     host's requires-python allows
#   --versions        say the release the host is at, the one this copy of
#                     the script came with and the newest the host can take,
#                     and sync nothing; it takes no tag
#   --host <dir>      the host; by default the nearest parent holding .lokf/
#   --source <dir>    a folder of wheels used as the only index (uv's
#                     --no-index --find-links); it must hold every package
#                     the lock names
#   --in-place        sync the files where they are, with no branch and no
#                     clean tree, for a host with other work in the tree.
#                     The sync's own files must be unchanged. The diff goes
#                     to --diff, or to .lokf/.cache/knowledge-sync-<tag>.diff.
#                     A host with no git, or with a gitignored .lokf/, is
#                     synced this way without the flag
#   --dry-run         read the release and report what a sync would copy,
#                     add, move and write; the pin is locked in a copy of
#                     its files
#   --diff <file>     write the sync's change as a unified diff, from the
#                     files as they were to the files as written, which
#                     `patch -R -p1` undoes. A diff cannot carry uv.lock or
#                     a binary file, so those are kept as they were under
#                     <file>.before/, to copy back
#   --branch          work on sync-<tag>, from origin's default branch
#   --commit          --branch, then commit the sync there
#   --push            --commit, then push the branch to origin
#   --pr              --push, then open the pull request with gh, from
#                     .github/PULL_REQUEST_TEMPLATE/knowledge-sync.md
#   --changed <file>  write the paths the sync changed or added, one a line
#   --report <file>   write the report as Markdown, for a pull request body
#   --no-checks       skip the sidecar's checks
#   --apply <patch>   apply a patch a sync made to this clean checkout, for
#                     the workflow's privileged job: check its paths and pin,
#                     lock the pin again from the index and compare, and move
#                     every workflow change into --held for a person to apply
#   --held <file>     where --apply writes the held workflow changes
#   --workflow <step> run one step of knowledge-sync.yaml (read, sync, lock,
#                     apply or publish), with its inputs in the job's
#                     environment; only read may leave out the tag
#
# KNOWLEDGE_SYNC_INDEX_WAIT, a number of seconds, keeps asking the index for
# a release it does not show yet, for a sync asked right after the release:
# a mirror trails PyPI by a minute or so. Unset or 0, a missing release is
# final. In a workflow step it defaults to 600.
#
# Exit 0 when the host is synced or already was. Exit 1 when the host was
# skipped (no .lokf/, uncommitted changes, the branch exists, or a branch
# asked for where git shows no diff) or a check failed. Exit 2 when the
# arguments or the release are unusable, or a file the sync writes is not
# one it can write.
#
# Everything runs inside main(), called on the last line: bash reads a
# function whole before running it, so the sync can overwrite this file.
set -euo pipefail

repo_url="https://github.com/noelmcloughlin/knowledge-trust-ladder"
pyproject=".lokf/pyproject.toml"
lock=".lokf/uv.lock"
# The release's folders, inside the installed package.
sidecar_in="ktl/skills/ktl-sidecar/templates"
website_in="ktl/skills/ktl-website/templates"
librarian_in="ktl/skills/ktl-librarian/SKILL.md"
# The pin, as the template writes it: one dependency line naming one release.
pin_re='^[[:space:]]*"ktl==([0-9]+\.[0-9]+\.[0-9]+)"[[:space:]]*,?[[:space:]]*(#.*)?$'
# The other lines the `pinned` rule writes into pyproject.toml: the floor,
# and the lokf and rust-just dependencies, each as the template writes it.
floor_re='^[[:space:]]*requires-python[[:space:]]*=[[:space:]]*">=3\.[0-9]+"[[:space:]]*(#.*)?$'
lokf_re='^[[:space:]]*"lokf(\[[a-z,]*\])?>=[0-9]+\.[0-9]+\.[0-9]+"[[:space:]]*,?[[:space:]]*(#.*)?$'
just_re='^[[:space:]]*"rust-just==[0-9]+\.[0-9]+\.[0-9]+"[[:space:]]*,?[[:space:]]*(#.*)?$'
# The README and its link to LOKF's schema for a reader without Python, the
# `floored` rule's line. The second group is the commit, tag or branch the
# link names.
readme=".lokf/README.md"
justfile=".lokf/justfile"
schema_link_re='(raw\.githubusercontent\.com/nicholsn/lokf|github\.com/nicholsn/lokf/blob)/([^/[:space:]<>()]+)/lokf\.yaml'
# The workflow's own branch, and the name its commits carry.
sync_branch="knowledge-sync"
bot="knowledge-sync[bot]"

# The manifest's header says what each rule means. The rules this copy of
# the script knows:
manifest="knowledge-sync.manifest"
rules="copy titled pinned always needs core floored chosen"
# The site files a host owns. The sync keeps the rest of the site templates,
# and the deploy workflow, current where site.toml is in website/ or
# ktl-website/.
website_owned=("site.toml" "README.md" "assets/css/custom.css")

usage() {
  sed -n '/^# Usage:/,/^# Exit 0/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
  exit 2
}
die() { echo "knowledge-sync: $*" >&2; exit 2; }
# The sync writes plain files alone, never through a link: <path>. Every
# target is checked before the first is written.
plain_file() {
  [[ ! -L "$1" ]] || die "$1 is a link, and the sync writes plain files alone"
  [[ ! -d "$1" ]] || die "$1 is a folder, where the sync writes a file"
  [[ ! -e "$1" || -w "$1" ]] || die "$1 cannot be written"
}

# Lock the pin from the index: <project folder> [uv args...]. uv's words are
# the output when it fails. For KNOWLEDGE_SYNC_INDEX_WAIT seconds, a release
# the index does not show yet is asked for again, as the header says.
lock_pin() {
  local dir="$1" waited=0 wait="${KNOWLEDGE_SYNC_INDEX_WAIT:-0}" said step
  shift
  [[ "$wait" =~ ^[0-9]+$ ]] || { echo "KNOWLEDGE_SYNC_INDEX_WAIT is '$wait', not a number of seconds"; return 2; }
  while :; do
    if said="$(cd "$dir" && uv lock --quiet --refresh-package ktl "$@" 2>&1)"; then return 0; fi
    if (( waited < wait )) && grep -qF "no version of ktl==" <<< "$said"; then
      step=$(( wait - waited < 30 ? wait - waited : 30 ))
      echo "   waiting  the index does not show the release yet; asking again in $step s" >&2
      sleep "$step"; waited=$(( waited + step ))
      continue
    fi
    printf '%s\n' "$said"
    return 1
  done
}

# The run's temporary folder, and the undo for a stop before every file the
# sync writes is checked: the pin's two files, and in branch mode the branch
# the host was on. After that the files stay, and a stop leaves the diff of
# what was written so far in record_to, where git shows none.
work=""
undo_host=""; undo_previous=""; undo_branch=""
record_to=""; record_host=""
# shellcheck disable=SC2329 # main runs it from `trap cleanup EXIT`
cleanup() {
  if [[ -n "$undo_host" ]]; then
    local f
    for f in "$pyproject" "$lock"; do
      if [[ -f "$work/undo/${f##*/}" ]]; then cat "$work/undo/${f##*/}" > "$undo_host/$f"; else rm -f "$undo_host/$f"; fi
    done
    if [[ -n "$undo_branch" ]]; then
      git -C "$undo_host" switch --quiet "$undo_previous" 2>/dev/null && git -C "$undo_host" branch --quiet -D "$undo_branch" 2>/dev/null || true
    fi
  fi
  if [[ -n "$record_to" ]]; then
    echo "   stopped  part-way: some of the host's files are synced, and the rest are as they were" >&2
    write_diff "$record_host" "$record_to" host >&2 || true
  fi
  [[ -z "$work" ]] || rm -rf "$work"
}

# Write the sync's change as a unified diff, and say where: <host> <file>
# <side>. Each file the sync planned is compared as it was, under before/,
# with the host's copy now, or in a dry run (<side> is `after`) with the
# bytes the sync would write. A diff cannot carry uv.lock or a binary file,
# so each is copied as it was to <file>.before/, at its path in the host.
write_diff() {
  local host="$1" out="$2" side="$3" f now tmp kept=() new=()
  tmp="$(mktemp)"
  : > "$out"
  while IFS= read -r f; do
    now="$host/$f"; [[ "$side" == host ]] || now="$work/after/$f"
    [[ -f "$now" ]] || continue
    if [[ -f "$work/before/$f" ]]; then
      ! cmp -s "$work/before/$f" "$now" || continue
      diff -u -L "a/$f" -L "b/$f" "$work/before/$f" "$now" > "$tmp" || true
    else
      diff -u -L /dev/null -L "b/$f" /dev/null "$now" > "$tmp" || true
    fi
    if [[ "$f" != "$lock" ]] && ! grep -q '^Binary files ' < <(head -n 1 "$tmp"); then
      cat "$tmp" >> "$out"
    elif [[ "$side" != host ]]; then
      :
    elif [[ -f "$work/before/$f" ]]; then
      mkdir -p "$out.before/$(dirname "$f")"
      cat "$work/before/$f" > "$out.before/$f"
      kept+=("$f")
    else
      new+=("$f")
    fi
  done < <(cd "$work/after" 2>/dev/null && find . -type f | sed 's#^\./##' | LC_ALL=C sort)
  rm -f "$tmp"
  if [[ "$side" == host ]]; then
    echo "   diff     $out: the sync's change, which patch -R -p1 undoes from $host"
  else
    echo "   diff     $out: the change a sync would make"
  fi
  for f in ${kept[@]+"${kept[@]}"}; do echo "   diff     $out.before/$f: $f as it was, which a diff cannot carry; copy it back to undo it"; done
  for f in ${new[@]+"${new[@]}"}; do echo "   diff     $f is new, and a diff cannot carry it; delete it to undo it"; done
}

# The version a host's pyproject.toml pins ktl to, or nothing: <file>, or
# the file's text on stdin.
pinned() { sed -nE "s/$pin_re/\\1/p" "$@" | head -n 1; }

# Whether a pyproject.toml writes its dependencies as the template does,
# one quoted dependency a line between `dependencies = [` and a `]` of its
# own: <file>. The sync reads and writes that list line by line, so a list
# on one line, or with two dependencies on a line, is not one it can add to.
deps_by_line() {
  awk '
    /^dependencies[ \t]*=/ {
      if (seen || $0 !~ /^dependencies[ \t]*=[ \t]*\[[ \t]*(#.*)?$/) { bad = 1; exit }
      in_list = 1; seen = 1; next
    }
    in_list && /^[ \t]*\][ \t]*(#.*)?$/ { in_list = 0; closed = 1; next }
    in_list && !/^[ \t]*(#.*)?$/ && !/^[ \t]*"[^"]*"[ \t]*,?[ \t]*(#.*)?$/ { bad = 1; exit }
    END { exit (bad || !closed) ? 1 : 0 }' "$1"
}

# Add one line last in the dependencies list, indented as the line before
# it: <file> <line>.
add_dep() {
  local tmp; tmp="$(mktemp)"
  awk -v line="$2" '
    /^dependencies[ \t]*=[ \t]*\[/ { in_list = 1; indent = "    " }
    in_list && /^[ \t]*\]/ { print indent line; in_list = 0 }
    in_list && /^[ \t]*"/ { match($0, /^[ \t]*/); indent = substr($0, 1, RLENGTH) }
    { print }' "$1" > "$tmp"
  cat "$tmp" > "$1"; rm -f "$tmp"
}

# Set the pin: move the line to <version>, or add it to a file that has
# none: <file> <version>.
set_pin() {
  if [[ -n "$(pinned "$1")" ]]; then
    sed -i.sync-bak -E "s/^([[:space:]]*\"ktl==)[0-9]+\.[0-9]+\.[0-9]+(\")/\\1$2\\2/" "$1"
    rm -f "$1.sync-bak"
  elif deps_by_line "$1"; then
    add_dep "$1" "\"ktl==$2\","
  else
    die "$pyproject has no ktl pin on a line of its own, and its dependencies list is not written one dependency a line, so the sync cannot add one; write each dependency on its own line, with \"ktl==$2\" among them, and run the sync again"
  fi
}

# The floor a pyproject.toml names, as 3.N, or nothing when it has none or
# writes it another way than ">=3.N": <file>, or the text on stdin.
floor_of() { sed -nE 's/^[[:space:]]*requires-python[[:space:]]*=[[:space:]]*">=(3\.[0-9]+)"[[:space:]]*(#.*)?$/\1/p' "$@" | head -n 1; }
# What a pyproject.toml gives requires-python, quotes and all, or nothing
# when the key is not there: <file>.
floor_value() { sed -nE 's/^[[:space:]]*requires-python[[:space:]]*=[[:space:]]*//p' "$1" | sed -E 's/[[:space:]]*(#.*)?$//' | head -n 1; }
# The oldest Python a host allows, as the option that makes uv pick releases
# for it, or nothing where the host names none: <pyproject.toml>. Without the
# option uv picks for the machine's own Python, and passes over a release
# that needs a later one. An old python3 would then keep the host at an old
# release, with nothing said.
for_python() {
  local oldest
  oldest="$(floor_value "$1" | grep -oE '3\.[0-9]+' | sort -V | head -n 1)" || true
  if [[ -n "$oldest" ]]; then printf '%s\n' "--python-version=$oldest"; fi
}
# One dependency line without its indent, comma and comment: <line>.
bare_dep() { printf '%s\n' "$1" | sed -E 's/^[[:space:]]*//; s/[[:space:]]*,?[[:space:]]*(#.*)?$//'; }
# The lokf floor a pyproject.toml names, as X.Y.Z, or nothing when its lokf
# line is not written as the template writes it: <file>.
lokf_floor() {
  local line form='^"lokf(\[[a-z,]*\])?>=([0-9]+\.[0-9]+\.[0-9]+)"$'
  line="$(bare_dep "$(dep_line "$1" lokf)")"
  if [[ "$line" =~ $form ]]; then printf '%s\n' "${BASH_REMATCH[2]}"; fi
}
# Whether a line names release <version> as vX.Y.Z: <line> <version>.
names_release() { local re="v${2//./[.]}([^0-9]|\$)"; [[ -n "$2" && "$1" =~ $re ]]; }
# The commit, tag or branch a line's link to LOKF's schema names: <line>.
link_ref() { if [[ "$1" =~ $schema_link_re ]]; then printf '%s\n' "${BASH_REMATCH[2]}"; fi; }
# Whether a line is a list item whose one link is LOKF's schema, in angle
# brackets: <line>.
link_item() { [[ -z "$(link_fault "$1")" ]]; }
# What keeps a line from being such an item, in words, or nothing: <line>.
# GitHub also makes a link of a web address without angle brackets, of a
# word that starts www., of an email address and of text in square
# brackets, so the rest of the line holds none of these.
link_fault() {
  local re="<https://$schema_link_re>" other='[][<>]|://|www\.|[[:alnum:]._+-]@[[:alnum:]_-]+\.[[:alnum:]]'
  if [[ "$1" != "- "* ]]; then
    echo "the line that links LOKF's schema does not start with \"- \", and the sync writes over only such a line"
  elif [[ "$1" =~ $re ]]; then
    if [[ "${1/"${BASH_REMATCH[0]}"/}" =~ $other ]]; then
      echo "the line that links LOKF's schema holds another link or an email address too, which the sync's line would drop"
    fi
  else
    echo "the line that links LOKF's schema does not give it as an https address in angle brackets, and the sync writes over only such a line"
  fi
}
# Whether a line is the one the floored rule writes for lokf floor <floor>:
# such an item, linking a commit, that names the floor's release: <line>
# <floor>.
floored_line() { link_item "$1" && [[ "$(link_ref "$1")" =~ ^[0-9a-f]{40}$ ]] && names_release "$1" "$2"; }
# The line that carries both the host's and the template's for one package:
# <package> <host's line> <template's line>, each bare. The extras are the
# two sets together, the host's first, and the version is the higher, so a
# line the host raised stays. It fails on a line not written as the template
# writes it, which the sync leaves alone.
raised_dep() {
  local form have_extras="" extras version
  case "$1" in
    lokf)
      form='^"lokf(\[([a-z,]*)\])?>=([0-9]+\.[0-9]+\.[0-9]+)"$'
      [[ "$2" =~ $form ]] || return 1
      have_extras="${BASH_REMATCH[2]}"; version="${BASH_REMATCH[3]}"
      [[ "$3" =~ $form ]] || return 1
      extras="$(printf '%s\n' "$have_extras" "${BASH_REMATCH[2]}" | tr ',' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -)"
      version="$(printf '%s\n%s\n' "$version" "${BASH_REMATCH[3]}" | sort -V | tail -n 1)"
      printf '"lokf%s>=%s"\n' "${extras:+[$extras]}" "$version" ;;
    rust-just)
      form='^"rust-just==([0-9]+\.[0-9]+\.[0-9]+)"$'
      [[ "$2" =~ $form ]] || return 1
      version="${BASH_REMATCH[1]}"
      [[ "$3" =~ $form ]] || return 1
      printf '"rust-just==%s"\n' "$(printf '%s\n%s\n' "$version" "${BASH_REMATCH[1]}" | sort -V | tail -n 1)" ;;
    *) return 1 ;;
  esac
}
# The dependency line of one package, or nothing: <file> <package>. The
# name is read before any extras or version, with _ and . as -.
dep_line() {
  awk -v pkg="$2" '
    /^dependencies[ \t]*=[ \t]*\[/ { in_list = 1; next }
    in_list && /^[ \t]*\]/ { exit }
    in_list && /^[ \t]*"/ {
      name = $0; sub(/^[ \t]*"/, "", name); sub(/[\[=<>!~;" ].*$/, "", name)
      gsub(/[_.]/, "-", name)
      if (tolower(name) == pkg) { print; exit }
    }' "$1"
}

# The `pinned` rule: write the template's floor and its lokf, rust-just and
# ktl lines into the host's file, with ktl at <version>: <host file>
# <template> <version>. A line only rises: the host keeps a floor, a lokf
# version or extra, or a rust-just pin above the template's, as Dependabot
# may have left it. Each dependency goes over the host's line for the same
# package, or last in the list. Each line written is printed as "wrote
# <what>: <new> (was <old>)" or "(added)". A value written another way than
# the template writes it stays, and is printed as "left <what>: <why>".
migrate_pyproject() {
  local file="$1" template="$2" version="$3" floor value want have was pkg line tmp
  floor="$(floor_of "$template")"
  value="$(floor_value "$file")"
  have="$(floor_of "$file")"
  if [[ -z "$floor" ]]; then
    :
  elif [[ -n "$value" && -z "$have" ]]; then
    echo "left requires-python: $value stays, since the sync reads a floor only as \">=3.N\"; the release's is \">=$floor\""
  elif [[ -z "$have" || "$(printf '%s\n%s\n' "$have" "$floor" | sort -V | head -n 1)" != "$floor" ]]; then
    line="$(grep -E "$floor_re" "$template" | head -n 1)"
    tmp="$(mktemp)"
    if [[ -n "$have" ]]; then
      awk -v line="$line" '!done && /^[ \t]*requires-python[ \t]*=/ { print line; done = 1; next } { print }' "$file" > "$tmp"
    else
      awk -v line="$line" '{ print } !done && /^\[project\]/ { print line; done = 1 }' "$file" > "$tmp"
    fi
    cat "$tmp" > "$file"; rm -f "$tmp"
    echo "wrote requires-python: >=$floor (was ${have:+>=}${have:-unset})"
  fi
  if ! deps_by_line "$file"; then
    echo "left dependencies: the list is not written one dependency a line, so its lokf and rust-just lines stay as they are"
    return 0
  fi
  for pkg in lokf rust-just ktl; do
    line="$(bare_dep "$(dep_line "$template" "$pkg")")"
    [[ -n "$line" ]] || continue
    [[ "$pkg" != ktl ]] || line="\"ktl==$version\""
    have="$(dep_line "$file" "$pkg")"
    if [[ -z "$have" ]]; then
      add_dep "$file" "$line,"
      echo "wrote $pkg: $line (added)"
      continue
    fi
    was="$(bare_dep "$have")"
    want="$line"
    if [[ "$pkg" != ktl ]] && ! want="$(raised_dep "$pkg" "$was" "$line")"; then
      echo "left $pkg: $was stays, since the sync reads the line only as the template writes it; the release's is $line"
      continue
    fi
    [[ "$was" != "$want" ]] || continue
    tmp="$(mktemp)"
    awk -v line="$want," -v old="$have" '!done && $0 == old { match($0, /^[ \t]*/); print substr($0, 1, RLENGTH) line; done = 1; next } { print }' "$file" > "$tmp"
    cat "$tmp" > "$file"; rm -f "$tmp"
    echo "wrote $pkg: $want (was $was)"
  done
}

# One package's entry of a project's lock, with its hashes, as a
# requirements file uv reads: <project folder> [<package>, by default ktl].
# Nothing when the lock does not name the package.
locked() {
  (cd "$1" && uv export --frozen --quiet --no-header --no-annotate --no-emit-project 2>/dev/null) \
    | awk -v pkg="${2:-ktl}==" 'index($0, pkg) == 1 { p = 1 } p { print; if ($0 !~ /\\$/) exit }' || true
}

# The sync's own changelog entry, as this copy and earlier ones wrote it:
# one line, whose first sentence ends at the link to the release, followed
# only by sentences a sync wrote. Earlier copies set that first sentence in
# bold. A line a person reworded or added to is theirs.
# shellcheck disable=SC2016 # the backticks are Markdown's code spans
list_re='`[^`]+`((, | and )`[^`]+`)*'
said_re="The release changed $list_re here|The sync also wrote the template over a local edit of $list_re|None of the sidecar copies this repository carries changed|$list_re is LOKF core from lokf [0-9]+[.][0-9]+[.][0-9]+, the release \`[^\`]+\` pins|The copy here differed from that release's file, a local edit|No plugin change"
first_re="The (sidecar copies and the skills pin are|skills pin is) at Knowledge Trust Ladder [[]v[0-9]+[.][0-9]+[.][0-9]+][(]https://[^ ()]+[)][.]"
own_entry_re="^- (${first_re}|[*][*]${first_re}[*][*])( ($said_re)[.])*\$"

# The awk function that finds the sync's own entries under "## [Unreleased]",
# for each program that reads them. mark_own() sets own[i] for each, from
# key[], the file's lines without their CR, with own_entry_re in OWN. An
# entry that goes on to an indented line, next or after blank lines, is a
# person's, since Markdown reads that line as part of the entry.
own_awk='
function mark_own(   i, j, u, e) {
  for (i = 1; i <= NR; i++) if (key[i] == "## [Unreleased]") { u = i; break }
  if (!u) return
  e = NR + 1
  for (i = u + 1; i <= NR; i++) if (key[i] ~ /^## /) { e = i; break }
  for (i = u + 1; i < e; i++) {
    if (key[i] !~ ENVIRON["OWN"]) continue
    for (j = i + 1; j < e && key[j] ~ /^[ \t]*$/; j++) ;
    if (j == e || key[j] !~ /^[ \t]+[^ \t]/) own[i] = 1
  }
}'

# The first of the sync's own entries under "## [Unreleased]", or nothing:
# <changelog>.
own_entry() {
  OWN="$own_entry_re" awk "$own_awk"'
    { key[NR] = $0; sub(/\r$/, "", key[NR]) }
    END { mark_own(); for (i = 1; i <= NR; i++) if (own[i]) { print key[i]; exit } }' "$1"
}

# Add the entry under "## [Unreleased]": in place of the sync's own entries
# there, at the first one's line, or else at the end of the "### Changed"
# section, which is added at the end of Unreleased when it is missing. A
# file with CRLF line endings keeps them, and the added lines get them too.
# A file whose last line has no line end still has none after, so the entry
# is the one change. Return 3 when the file has no "## [Unreleased]" heading.
add_entry() {
  local file="$1" entry="$2" tmp open=0
  tmp="$(mktemp)"
  if [[ -s "$file" && -n "$(tail -c 1 "$file")" ]]; then open=1; fi
  if OWN="$own_entry_re" awk -v entry="$entry" -v open="$open" "$own_awk"'
    function emit(text) { out[++n] = text }
    { line[NR] = $0; key[NR] = $0; sub(/\r$/, "", key[NR]) }
    END {
      u = 0; e = NR + 1; s = 0; o = 0; nl = ""
      for (i = 1; i <= NR; i++) if (key[i] == "## [Unreleased]") { u = i; break }
      if (u == 0) exit 3
      if (line[u] ~ /\r$/ || (open && u == NR && line[1] ~ /\r$/)) nl = "\r"
      # The last line takes the line end it lacked, as a line may follow it.
      if (open) line[NR] = line[NR] nl
      for (i = u + 1; i <= NR; i++) if (key[i] ~ /^## /) { e = i; break }
      mark_own()
      for (i = u + 1; i < e; i++) if (own[i]) { o = i; break }
      for (i = u + 1; i < e; i++) if (key[i] ~ /^### Changed[ \t]*$/) { s = i; break }
      if (o) {
        for (i = 1; i <= NR; i++) if (i == o) { emit(entry nl) } else if (!own[i]) { emit(line[i]) }
      } else {
        t = e; last = (s ? s : u)
        if (s) for (i = s + 1; i < e; i++) if (key[i] ~ /^### /) { t = i; break }
        for (i = last + 1; i < t; i++) if (key[i] !~ /^[ \t]*$/) last = i
        for (i = 1; i <= last; i++) emit(line[i])
        if (!s) { emit(nl); emit("### Changed" nl) }
        if (!s || last == s) emit(nl)
        emit(entry nl)
        for (i = last + 1; i <= NR; i++) emit(line[i])
      }
      # The file ends as it did: with a line end, or with none.
      if (open) sub(/\r$/, "", out[n])
      for (i = 1; i < n; i++) print out[i]
      printf "%s%s", out[n], (open ? "" : "\n")
    }' "$file" > "$tmp"; then
    cat "$tmp" > "$file"
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  return 3
}

# The entry a sync to <tag> writes: <host> <its changelog as it stands>
# <tag> <the release the pin names, or nothing>. It names the release in one
# sentence, and the report and the pull request list the files. Its
# link starts where the first of the sync's own entries under Unreleased
# did, so the host's next release carries one entry for every release since
# its last. "No plugin change" is added for an Obsidian plugin, whose root
# manifest.json names minAppVersion.
entry_of() {
  local host="$1" file="$2" tag="$3" from="$4" earlier="" link tail="" from_re='/compare/(v[0-9]+\.[0-9]+\.[0-9]+)\.\.\.v'
  link="$repo_url/blob/$tag/CHANGELOG.md"
  [[ -z "$from" || "$from" == "$tag" ]] || link="$repo_url/compare/$from...$tag"
  [[ ! -f "$file" ]] || earlier="$(own_entry "$file")"
  if [[ "$earlier" =~ $from_re && "${BASH_REMATCH[1]}" != "$tag" ]]; then
    link="$repo_url/compare/${BASH_REMATCH[1]}...$tag"
  elif [[ -n "$earlier" ]]; then
    link="$repo_url/blob/$tag/CHANGELOG.md"
  fi
  if [[ -f "$host/manifest.json" ]] && grep -q '"minAppVersion"' "$host/manifest.json"; then
    tail=" No plugin change."
  fi
  printf '%s\n' "- The sidecar copies and the skills pin are at Knowledge Trust Ladder [$tag]($link).$tail"
}

# The site's folder, the first of ktl-website/ and website/ that holds
# site.toml, as the website workflow picks it: <host>.
site_of() {
  local o
  for o in ktl-website website; do
    if [[ -f "$1/$o/site.toml" ]]; then printf '%s\n' "$o"; return; fi
  done
}

# The changelog the site shows, as a path from the host's root: <host>. It
# is CHANGELOG.md in the folder that site.toml's [params] source names, such
# as a fork's .linkml/, or else at the root. A line inside a multi-line
# string is not a key, as TOML reads it. A source outside the host, or not
# in plain characters, means the root.
changelog_of() {
  local site src="" up='(^|/)\.\.?(/|$)' dotgit='(^|/)\.[Gg][Ii][Tt](/|$)'
  site="$(site_of "$1")"
  if [[ -n "$site" ]]; then
    src="$(tr -d '\r' < "$1/$site/site.toml" | awk -v q="'" '
      ml != "" { if (index($0, ml)) ml = ""; next }
      /^[ \t]*#/ { next }
      /^[ \t]*\[/ { t = $0; sub(/#.*/, "", t); gsub(/[ \t]/, "", t); in_params = (t == "[params]"); next }
      !/=/ { next }
      {
        k = $0; sub(/=.*/, "", k); gsub(/[ \t]/, "", k); k = tolower(k)
        v = $0; sub(/^[^=]*=[ \t]*/, "", v); c = substr(v, 1, 3)
      }
      in_params && (k == "source" || k == "\"source\"" || k == (q "source" q)) {
        c = substr(v, 1, 1)
        if (c == "\"" || c == q) {
          r = substr(v, 2); e = index(r, c)
          if (e > 0 && (c == q || index(substr(r, 1, e - 1), "\\") == 0)) print substr(r, 1, e - 1)
        }
        exit
      }
      (c == "\"\"\"" || c == (q q q)) && !index(substr(v, 4), c) { ml = c }')"
  fi
  src="${src#./}"; src="${src%/}"
  if [[ -n "$src" && "$src" != "." && "$src" =~ $plain_path && "$src" != /* && ! "$src" =~ $up && ! "$src" =~ $dotgit ]]; then
    printf '%s/CHANGELOG.md\n' "$src"
  else
    printf 'CHANGELOG.md\n'
  fi
}

# The paths a sync may touch: the sidecar's and the site's copies, LOKF
# core, the pin and its lock, and the README, in the plain characters the
# templates use. The changelog is the one changelog_of names.
sync_paths='^(\.github/workflows/knowledge-[a-z]+\.yaml|\.github/PULL_REQUEST_TEMPLATE/knowledge-[a-z]+\.md|\.lokf/scripts/knowledge-[a-z]+\.(sh|py)|\.lokf/m365/[A-Za-z0-9._-]+|\.lokf/(schema/)?catalogue\.yaml|\.lokf/schema/(run-record|lokf)\.yaml|\.lokf/\.gitattributes|\.lokf/\.gitignore|\.lokf/justfile|\.lokf/pyproject\.toml|\.lokf/uv\.lock|\.lokf/README\.md|(ktl-)?website/.+)$'
site_paths='^(ktl-)?website/'
owned_paths='^(ktl-)?website/(site\.toml|README\.md|assets/css/custom\.css)$'
plain_path='^[]A-Za-z0-9._/@+[-]+$'

# The lines a staged change takes out of a file and puts in, each with its
# - or +, read after the first hunk header, so a line of the file that
# starts like a diff's header still counts: <file>.
staged_lines() { git diff --cached -U0 -- "$1" | awk 'body && /^[-+]/ { print; next } /^@@/ { body = 1 }'; }

# The lines a staged change takes out of the changelog, one a line: "own"
# for an entry an earlier sync wrote, as mark_own finds them in the
# committed file, or else "other", then a tab, the line's number there, a
# tab and the line: <changelog>. A last line that only gains the line end
# it lacked, since the entry now follows it, is not taken out.
removed_lines() {
  local old own
  old="$(mktemp)"
  git show "HEAD:$1" > "$old" 2>/dev/null || true
  own=" $(OWN="$own_entry_re" awk "$own_awk"'
    { key[NR] = $0; sub(/\r$/, "", key[NR]) }
    END { mark_own(); for (i = 1; i <= NR; i++) if (own[i]) printf "%d ", i }' "$old")"
  rm -f "$old"
  git diff --cached -U0 --no-color --no-ext-diff --no-textconv -- "$1" | AT="$own" awk '
    /^@@ / { n = substr($2, 2); sub(/,.*/, "", n); n += 0; body = 1; was = ""; next }
    !body { next }
    /^-/ { k++; text[k] = substr($0, 2); at[k] = n++; was = "-"; next }
    /^\\/ { if (was == "-") last = k; was = "\\"; next }
    /^\+/ { t = substr($0, 2); sub(/\r$/, "", t); if (last && !kept && t == text[last]) kept = last; was = "+"; next }
    { n++; was = " " }
    END {
      for (i = 1; i <= k; i++) {
        if (i == kept) continue
        t = text[i]; sub(/\r$/, "", t)
        print (index(ENVIRON["AT"], " " at[i] " ") ? "own" : "other") "\t" at[i] "\t" t
      }
    }'
}

# The lines a staged change adds to the changelog, one a line, without
# their CR: <changelog>. A last line that only gains the line end it lacked
# is not added.
added_lines() {
  git diff --cached -U0 --no-color --no-ext-diff --no-textconv -- "$1" | awk '
    /^@@ / { body = 1; was = ""; next }
    !body { next }
    /^-/ { last = substr($0, 2); was = "-"; next }
    /^\\/ { if (was == "-") { gained = last; has = 1 } was = "\\"; next }
    /^\+/ { t = substr($0, 2); sub(/\r$/, "", t); was = "+"; if (has && !got && t == gained) { got = 1; next } print t; next }
    { was = " " }'
}

# --apply, for knowledge-sync.yaml's privileged job, which trusts nothing the
# patch's maker decided. The patch may edit and add plain files on the paths
# above and the changelog this checkout's own site.toml names, taking out of
# that changelog only entries earlier syncs wrote, and must leave the pin at
# <tag>'s version. `uv lock`, run here from the checkout's lock,
# must write the patch's lock, so its hashes are the index's
# (`uv lock --locked` does not compare hashes). A workflow pushed with a
# token runs on that push with the repository's secrets, so every workflow
# change goes to <held>, a patch a person applies on top.
apply_patch() {
  local patch="$1" held="$2" tag="$3" lock_checked="${4:-}" paths wrong f full lane lines err changelog now
  [[ -f "$patch" ]] || die "no such patch: $patch"
  [[ -z "$(git status --porcelain)" ]] || die "the checkout has changes of its own; --apply takes a clean one"
  paths="$(git -c core.quotePath=false apply --numstat -- "$patch" | cut -f3-)" || die "$patch is not a patch git can read"
  changelog="$(changelog_of .)"
  wrong="$(printf '%s\n' "$paths" | grep -Ev "$sync_paths" | grep -vxF -- "$changelog" || true)"
  wrong+=$'\n'"$(printf '%s\n' "$paths" | grep -E "$owned_paths" || true)"
  wrong+=$'\n'"$(printf '%s\n' "$paths" | grep -Ev "$plain_path" || true)"
  wrong+=$'\n'"$(printf '%s\n' "$paths" | grep -iE '(^|/)\.git(/|$)' || true)"
  if [[ -n "${wrong//[$'\n\t ']/}" ]]; then
    printf '%s\n' "$wrong" | sed '/^$/d; s/^/   refused  /' >&2
    die "the patch touches paths a sync may not"
  fi
  # A sync edits and adds plain files, of mode 644 or 755.
  local summary; summary="$(git apply --summary -- "$patch")"
  wrong="$(printf '%s\n' "$summary" | grep -E '^ (delete mode|rename|copy) ' || true)"
  wrong+=$'\n'"$(printf '%s\n' "$summary" | grep -E '^ create mode ' | grep -vE '^ create mode 100(644|755) ' || true)"
  wrong+=$'\n'"$(printf '%s\n' "$summary" | grep -E '^ mode change ' | grep -vE '^ mode change 100(644|755) => 100(644|755) ' || true)"
  if [[ -n "${wrong//[$'\n\t ']/}" ]]; then
    printf '%s\n' "$wrong" | sed '/^$/d; s/^ */   refused  /' >&2
    die "the patch does more than edit and add plain files"
  fi
  git apply --index --whitespace=nowarn -- "$patch"
  # A .gitattributes line can have git and a forge show another file's
  # change as binary or as generated, which hides it from the review. A
  # sync's own line sets line endings alone. The lines are read as text and
  # without a NUL byte, which hides a file's lines from git's diff.
  while IFS= read -r f; do
    [[ "${f##*/}" == .gitattributes ]] || continue
    lines="$(git diff --cached -U0 --text --no-color --no-ext-diff --no-textconv -- "$f" | tr -d '\000' \
      | awk 'body && /^\+/ { print substr($0, 2); next } /^@@/ { body = 1 }' \
      | grep -vE '^[[:space:]]*(#.*)?$' \
      | grep -vE '^[^[:space:]]+([[:space:]]+(-?text|text=auto|eol=(lf|crlf)))+[[:space:]]*$' || true)"
    if [[ -n "$lines" ]]; then
      printf '%s\n' "$lines" | sed 's/^/   refused  /' >&2
      git reset --quiet --hard
      die "the patch adds a line to $f that sets more than line endings, and such a line can hide another file's change from a reviewer"
    fi
  done <<< "$paths"
  # pyproject.toml: the lines the `pinned` rule writes, as it writes them.
  # Each kind (the ktl pin, the floor, the lokf and the rust-just
  # dependency) comes as one line in, over at most one line out; the pin is
  # at <tag>'s version, and the other three only rise. The packages are
  # fixed by name; the versions are resolved again from the index below.
  if ! git diff --cached --quiet -- "$pyproject"; then
    lines="$(staged_lines "$pyproject")"
    if grep -vqE "$pin_re|$floor_re|$lokf_re|$just_re" < <(printf '%s\n' "$lines" | sed 's/^[-+]//'); then
      git reset --quiet --hard
      die "the patch changes $pyproject on a line other than the ktl pin, requires-python, or the lokf and rust-just dependencies"
    fi
    if grep -qE "$pin_re" < <(printf '%s\n' "$lines" | sed 's/^[-+]//') && [[ "$(printf '%s\n' "$lines" | grep '^+' | sed 's/^+//' | sed -nE "s/$pin_re/\\1/p")" != "${tag#v}" ]]; then
      git reset --quiet --hard
      die "the patch pins another ktl release than $tag, which this run syncs to, or removes the pin"
    fi
    local kind re gone came raised
    for kind in pin floor lokf rust-just; do
      case "$kind" in pin) re="$pin_re" ;; floor) re="$floor_re" ;; lokf) re="$lokf_re" ;; *) re="$just_re" ;; esac
      gone="$(printf '%s\n' "$lines" | sed -n 's/^-//p' | grep -E "$re" || true)"
      came="$(printf '%s\n' "$lines" | sed -n 's/^+//p' | grep -E "$re" || true)"
      [[ -n "$gone$came" ]] || continue
      if [[ "$(printf '%s\n' "$gone" | grep -c .)" -gt 1 || "$(printf '%s\n' "$came" | grep -c .)" -gt 1 ]]; then
        git reset --quiet --hard
        die "the patch changes $pyproject on more than one line of a kind the sync writes once"
      fi
      if [[ -z "$came" ]]; then
        git reset --quiet --hard
        die "the patch takes a line out of $pyproject that the sync only writes: $(bare_dep "$gone")"
      fi
      [[ -n "$gone" && "$kind" != pin ]] || continue
      if [[ "$kind" == floor ]]; then
        raised="$(printf '%s\n%s\n' "$(printf '%s\n' "$gone" | floor_of)" "$(printf '%s\n' "$came" | floor_of)" | sort -V | tail -n 1)"
        [[ "$raised" != "$(printf '%s\n' "$came" | floor_of)" ]] || continue
      else
        raised="$(raised_dep "$kind" "$(bare_dep "$gone")" "$(bare_dep "$came")" || true)"
        [[ "$raised" != "$(bare_dep "$came")" ]] || continue
      fi
      git reset --quiet --hard
      die "the patch lowers a line of $pyproject that the sync only raises: $(bare_dep "$gone") to $(bare_dep "$came")"
    done
  fi
  # The README: the floored rule's one line, in place of another. Both are
  # list items whose one link is LOKF's schema, and the new one links a
  # commit and names the lokf floor the patch leaves. Nothing here can tell
  # whether the commit is the one that release's tag names, so the pull
  # request does not say so.
  if ! git diff --cached --quiet -- "$readme"; then
    lines="$(staged_lines "$readme")"
    if [[ "$(git diff --cached -U0 -- "$readme" | grep -c '^@@')" != 1 ]] \
       || [[ "$(printf '%s\n' "$lines" | grep -c '^-')" != 1 || "$(printf '%s\n' "$lines" | grep -c '^+')" != 1 ]] \
       || ! link_item "$(printf '%s\n' "$lines" | sed -n 's/^-//p')" \
       || ! floored_line "$(printf '%s\n' "$lines" | sed -n 's/^+//p')" "$(lokf_floor "$pyproject")"; then
      git reset --quiet --hard
      die "the patch changes $readme other than the floored rule does: one list item linking LOKF's schema alone, in place of another, at a commit, naming the lokf floor"
    fi
  fi
  # The changelog: the entry, in place of what earlier syncs wrote under
  # Unreleased, which the pull request then says it replaces. The patch adds
  # that entry once, the "### Changed" heading where Unreleased lacked it,
  # and blank lines; the pull request vouches for no other added line.
  if ! git diff --cached --quiet -- "$changelog"; then
    # The staged file is the default branch's with the entry this copy of
    # the script writes for <tag>, so the entry's words, link and place are
    # the script's own. The compare is of what git stores, whatever line
    # endings the checkout has, and it alone decides: the two checks under
    # it name the lines of a patch it refuses.
    local want; want="$(mktemp)"
    if git show "HEAD:$changelog" > "$want" 2>/dev/null; then
      now="$(git show "HEAD:$pyproject" 2>/dev/null | pinned || true)"
      add_entry "$want" "$(entry_of . "$want" "$tag" "${now:+v$now}")" || true
    fi
    if ! git show ":$changelog" | cmp -s - "$want"; then
      rm -f "$want"
      lines="$(removed_lines "$changelog" | awk -F'\t' '$1 != "own" { print "   refused  line " $2 ": " $3 }')"
      if [[ -n "$lines" ]]; then
        printf '%s\n' "$lines" >&2
        git reset --quiet --hard
        die "the patch takes lines out of $changelog that no sync wrote, and a sync takes out only its own earlier entries under the Unreleased heading"
      fi
      lines="$(added_lines "$changelog" | OWN="$own_entry_re" awk '
        $0 ~ ENVIRON["OWN"] { if (entries++) print "   refused  " $0; next }
        $0 == "### Changed" || $0 ~ /^[ \t]*$/ { next }
        { print "   refused  " $0 }')"
      if [[ -n "$lines" ]]; then
        printf '%s\n' "$lines" >&2
        git reset --quiet --hard
        die "the patch adds lines to $changelog that a sync does not write: a sync adds its one entry, a \"### Changed\" heading and blank lines alone"
      fi
      git reset --quiet --hard
      die "the patch changes $changelog other than a sync to $tag does: it writes one entry, which names $tag and links $repo_url, under the Unreleased heading"
    fi
    rm -f "$want"
  fi
  # The pull request says the pin moves to <tag>, so the pin is there once
  # the patch is on, also where the patch leaves pyproject.toml alone.
  # Every line that reads as the pin is at <tag>: a second one, in another
  # list of the file, could be the line this check and the pull request read
  # while the dependency stays where it was.
  local where="out of $pyproject"
  now="$(sed -nE "s/$pin_re/\\1/p" "$pyproject" 2>/dev/null | sort -u || true)"
  if [[ "$now" != "${tag#v}" ]]; then
    [[ -z "$now" ]] || where="at v${now//$'\n'/ and v}"
    git reset --quiet --hard
    die "the patch leaves the ktl pin $where, not at $tag, which this run syncs to"
  fi
  # uv resolves the pin again from the index, and the patch's lock is the
  # one it writes. To read what a package needs, uv may build it, which runs
  # that package's code. So the workflow makes this check in its `lock` job,
  # whose token cannot write, and the job that holds the sync token is told
  # the check is made and does not run uv.
  if [[ "$lock_checked" != true ]] && ! git diff --cached --quiet -- "$pyproject" "$lock"; then
    if ! command -v uv >/dev/null 2>&1; then
      git reset --quiet --hard
      die "uv is not installed, and the lock the patch brings is checked with it"
    fi
    if git cat-file -e "HEAD:$lock" 2>/dev/null; then git show "HEAD:$lock" > "$lock"; else rm -f "$lock"; fi
    if ! err="$(lock_pin .lokf)"; then
      git reset --quiet --hard
      die "uv could not lock the patch's pin ($(printf '%s' "$err" | tr '\n' ' ' | cut -c1-300))"
    fi
    if ! git diff --quiet -- "$lock"; then
      git reset --quiet --hard
      die "the patch's $lock differs from the one uv resolves from the index for its pin, so it was not taken"
    fi
  fi
  # Hold every workflow change: the branch keeps the checkout's workflows.
  full="$(git write-tree)"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    if git cat-file -e "HEAD:$f" 2>/dev/null; then
      git show "HEAD:$f" > "$f"
    else
      git rm --cached --quiet -- "$f"
      rm -f -- "$f"
    fi
  done < <(git -c core.quotePath=false diff --cached --name-only -- .github/workflows/)
  if [[ -d .github/workflows ]]; then git add -- .github/workflows/; fi
  lane="$(git write-tree)"
  git diff --binary "$lane" "$full" -- .github/workflows/ > "$held"
  if ! git diff --cached --quiet -- .github/workflows/; then
    die "a workflow change is still staged; nothing is pushed"
  fi
  for f in $(git -c core.quotePath=false diff --cached --name-only); do echo "   staged   $f"; done
  for f in $(git -c core.quotePath=false diff --name-only "$lane" "$full"); do echo "   held     $f (a workflow change, for a person to apply)"; done
}

# The steps of knowledge-sync.yaml. Each runs from the host's root, reads its
# inputs from the job's environment and writes its outputs to $GITHUB_OUTPUT.
# references/automation.md describes the jobs.

# One output of the step: <name> <value>.
output() { printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; }

# Print the newest pull request from <branch> of this repository as number,
# state, merged and head commit. A fork's branch of that name is ignored.
last_pull_request() {
  gh api "repos/${GITHUB_REPOSITORY}/pulls?head=${GITHUB_REPOSITORY%%/*}:$1&state=all&sort=created&direction=desc&per_page=5" \
    --jq '.[] | [.number, .state, (.merged_at != null), .head.sha, (.head.repo.full_name // "-")] | @tsv' \
    | awk -F'\t' -v repo="$GITHUB_REPOSITORY" '!done && $1 ~ /^[0-9]+$/ && $4 ~ /^[0-9a-f]{40}$/ && $5 == repo { print; done = 1 }'
}

# Print the ktl pin pyproject.toml holds at <commit>, as vX.Y.Z, or nothing.
pin_at() {
  local version
  version="$(gh api "repos/${GITHUB_REPOSITORY}/contents/$pyproject?ref=$1" --jq .content 2>/dev/null | tr -d '\n' | base64 -d 2>/dev/null | pinned || true)"
  [[ -z "$version" ]] || echo "v$version"
}

# The `earlier` job: pick the release to sync to, or none: [<tag>]. It reads
# the pin, the newest release on the host's index, and the state of this
# workflow's branch and last pull request, never a title, body or comment.
workflow_read() {
  local wanted="$1" pin tag found python
  pin="$(pinned "$pyproject" 2>/dev/null || true)"
  if [[ -z "$pin" ]]; then
    echo "::notice::$pyproject pins no ktl yet, so this sync adds the pin at the release it syncs to."
  else
    pin="v$pin"
  fi
  if [[ -n "$wanted" ]]; then
    tag="$wanted"
  else
    python="$(for_python "$pyproject")"
    if ! found="$(cd .lokf && echo ktl | uv pip compile --quiet --no-deps --no-header --no-annotate ${python:+"$python"} - 2>"$RUNNER_TEMP/newest.err")"; then
      echo "::error::The newest ktl could not be read from this host's index ($(tr '\n' ' ' < "$RUNNER_TEMP/newest.err" | cut -c1-200)). A private index needs its credential in UV_INDEX_KNOWLEDGE_USERNAME and UV_INDEX_KNOWLEDGE_PASSWORD."
      return 1
    fi
    tag="v$(printf '%s\n' "$found" | sed -n 's/^ktl==//p' | head -n 1)"
    if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "::error::The newest ktl on this host's index is '$found', which is not a release this workflow can sync to."
      return 1
    fi
    if [[ -n "$pin" && "$(printf '%s\n%s\n' "$pin" "$tag" | sort -V | tail -n 1)" == "$pin" ]]; then
      echo "::notice::The pin is at $pin and the newest release is $tag, so there is nothing to sync."
      tag=""
    fi
  fi
  local open="" open_tag="" declined="" branch="" mine hand n state merged sha proposed others tip base
  if [[ -n "$tag" ]]; then
    mine="$(last_pull_request "$sync_branch")"
    hand="$(last_pull_request "sync-$tag")"
    if [[ -n "$mine" ]]; then
      IFS=$'\t' read -r n state merged sha _ <<< "$mine"
      proposed="$(pin_at "$sha")"
      if [[ "$state" == open && "$proposed" == "$tag" ]]; then
        echo "::notice::Pull request #$n from this workflow already proposes $tag and is still open, so this run stops here."
        tag=""
      elif [[ "$state" == open ]]; then
        # Only this workflow's own commits are replaced.
        others="$(gh api "repos/${GITHUB_REPOSITORY}/pulls/$n/commits?per_page=100" --jq "[.[] | select(.commit.committer.name != \"$bot\")] | length")"
        if [[ "$others" == 0 ]]; then
          open="$n"; open_tag="$proposed"; branch="$sha"
          echo "Pull request #$n from this workflow proposes ${proposed:-an unknown release} and is still open, so this run refreshes it to $tag."
        else
          echo "::notice::Pull request #$n from this workflow is still open and carries a commit a person added, so this run leaves it alone and stops here. Merge or close it first."
          tag=""
        fi
      elif [[ "$merged" == false && "$proposed" == "$tag" ]]; then
        declined="$n"
      fi
    fi
    if [[ -n "$tag" && -n "$hand" ]]; then
      IFS=$'\t' read -r n state merged _ <<< "$hand"
      if [[ "$state" == open ]]; then
        echo "::notice::Pull request #$n, opened by hand from sync-$tag, already proposes $tag and is still open, so this run stops here."
        tag=""
      elif [[ "$merged" == false ]]; then
        declined="$n"
      fi
    fi
    # With no open pull request, overwrite the branch only when every commit
    # on it is this workflow's own, and lease the push to the tip read here.
    if [[ -n "$tag" && -z "$open" ]]; then
      tip="$(gh api "repos/${GITHUB_REPOSITORY}/git/ref/heads/$sync_branch" --jq .object.sha 2>/dev/null || true)"
      if [[ "$tip" =~ ^[0-9a-f]{40}$ ]]; then
        base="$(gh api "repos/${GITHUB_REPOSITORY}" --jq .default_branch)"
        others="$(gh api "repos/${GITHUB_REPOSITORY}/compare/$base...$tip" --jq "[.commits[] | select(.commit.committer.name != \"$bot\")] | length")"
        if [[ "$others" != 0 ]]; then
          echo "::notice::The $sync_branch branch holds a commit this workflow did not make and has no open pull request, so this run leaves it alone and stops here. Merge it or delete the branch first."
          tag=""
        else
          branch="$tip"
        fi
      fi
    fi
    if [[ -n "$tag" && -n "$declined" && "${GITHUB_EVENT_NAME:-}" == schedule ]]; then
      echo "::notice::A person closed pull request #$declined, which proposed $tag, without merging. A scheduled run proposes it no more. A run a person starts takes it up again."
      tag=""
    fi
  fi
  output tag "$tag"
  output from "$pin"
  output open "$open"
  output open_tag "$open_tag"
  output declined "$declined"
  output branch "$branch"
  [[ -z "$tag" ]] || echo "Syncing to $tag, from ${pin:-no pin}."
}

# The `sync` job: run the sync and write the changed files as a patch:
# <tag>. It skips the checks, which the pull request runs.
workflow_sync() {
  local tag="$1" changed="$RUNNER_TEMP/changed.txt" report="$RUNNER_TEMP/report.md" path
  ( main --host "$PWD" --no-checks --changed "$changed" --report "$report" "$tag" )
  if [[ ! -s "$changed" ]]; then
    output changed false
    echo "::notice::The copies and the pin match $tag already, so there is nothing to sync."
    return 0
  fi
  output changed true
  { echo "## Knowledge sync to $tag"; echo; cat "$report"; } >> "$GITHUB_STEP_SUMMARY"
  # Stop git from running any command a config file names.
  g() { git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c diff.external= "$@"; }
  while IFS= read -r path; do
    [[ -z "$path" ]] || g add -- "$path"
  done < "$changed"
  g diff --cached --binary --no-ext-diff --no-textconv > "$RUNNER_TEMP/sync.patch"
  output digest "$(sha256_of "$RUNNER_TEMP/sync.patch")"
}

# The SHA-256 of a file, with the tool the runner has: <file>.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# Stop unless the patch is the one the `sync` job wrote, by the SHA-256 that
# job gave: a job between the two could put another in the run's artifact.
# A workflow from before the digest gives none, and the patch is taken.
same_patch() {
  [[ -n "${SYNC_PATCH_SHA256:-}" ]] || return 0
  [[ "$(sha256_of "$1")" == "$SYNC_PATCH_SHA256" ]] \
    || die "the patch is not the one the sync job wrote: its SHA-256 differs from the one that job gave"
}

# The `lock` job: every check of the patch, the one uv makes among them, in
# a job whose token cannot write. Nothing it writes leaves the job but its
# word that the checks passed: <tag>.
workflow_lock() {
  same_patch "$RUNNER_TEMP/sync.patch"
  apply_patch "$RUNNER_TEMP/sync.patch" "$RUNNER_TEMP/workflows.patch" "$1"
  output checked true
}

# The `publish` job, without the token: check and apply the patch, and hold
# the workflow changes: <tag>.
workflow_apply() {
  local held="$RUNNER_TEMP/workflows.patch" self=".lokf/scripts/knowledge-sync.sh" checked=""
  same_patch "$RUNNER_TEMP/sync.patch"
  # The `lock` job's word counts for the patch its SHA-256 names, and for no
  # other: with no SHA-256 given, this step has uv check the lock itself.
  [[ -z "${SYNC_PATCH_SHA256:-}" ]] || checked="${SYNC_LOCK_CHECKED:-}"
  apply_patch "$RUNNER_TEMP/sync.patch" "$held" "$1" "$checked"
  # The job's next step runs this script with the sync token, and the patch
  # may bring another copy of it. So the checkout keeps the default branch's
  # copy, and the index, which the commit is made from, keeps the patch's:
  # no code the patch wrote runs with that token. The copy is moved into
  # place, so the file this step is read from is not written to.
  if ! git diff --quiet HEAD -- "$self"; then
    git show "HEAD:$self" > "$RUNNER_TEMP/knowledge-sync.sh"
    mv -f "$RUNNER_TEMP/knowledge-sync.sh" "$self"
  fi
  if [[ -s "$held" ]]; then output held true; else output held false; fi
}

# Write the held workflow changes as Markdown for the summary and the pull
# request: <patch> <tag> <1 if the sync has a branch, else 0>.
held_section() {
  local held="$1" tag="$2" on_branch="$3" bt='`' fence='````'
  echo "### Workflow changes held for a person"
  echo
  if [[ "$on_branch" -eq 1 ]]; then
    echo "This release also changes these workflows. They are not on the branch: a workflow pushed with a token runs on that push, with this repository's secrets, before anyone has read it."
  else
    echo "This release changes these workflows and nothing else here, so no pull request was opened. A workflow pushed with a token runs on that push, with this repository's secrets, before anyone has read it."
  fi
  echo
  git -c core.quotePath=false apply --numstat "$held" | cut -f3- | sed "s/.*/- ${bt}&${bt}/"
  echo
  if [[ "$(wc -c < "$held")" -le 50000 ]]; then
    # Use a fence longer than any run of backticks in the diff, so the diff
    # cannot close it.
    while grep -qF "$fence" "$held"; do fence="$fence$bt"; done
    echo "<details><summary>The held diff</summary>"
    echo
    echo "${fence}diff"
    cat "$held"
    echo "$fence"
    echo
    echo "</details>"
  else
    echo "The diff is too long to show here. It is the run's ${bt}knowledge-sync-workflows${bt} artifact."
  fi
  echo
  if [[ "$on_branch" -eq 1 ]]; then
    echo "Once you have read them, apply them on this branch. If you merge without them, the workflows stay as they are until the next sync offers them again."
  else
    echo "Once you have read them, apply them on a branch from the default branch, and open its pull request:"
  fi
  echo
  echo '```sh'
  echo "gh run download ${GITHUB_RUN_ID:-<run id>} --repo ${GITHUB_REPOSITORY} --name knowledge-sync-workflows"
  if [[ "$on_branch" -eq 1 ]]; then
    echo "git switch $sync_branch && git pull"
  else
    echo "git switch -c sync-workflows-$tag"
  fi
  echo "git apply workflows.patch && git add .github/workflows"
  if [[ "$on_branch" -eq 1 ]]; then
    echo "git commit -m \"chore(sidecar): sync workflows from $tag\" && git push"
  else
    echo "git commit -m \"chore(sidecar): sync workflows from $tag\" && git push -u origin HEAD"
  fi
  echo '```'
  echo
  echo "Without gh, the artifact is on the run's page: ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID:-}."
}

# Read this repository with the token before the push, which refuses a bad
# token without saying why: <token>. Stop when GitHub refuses the token,
# with 401, or the token cannot see the repository, with 403 or 404; leave
# any other answer to the push. For a personal access token, set
# token_expiry to the day GitHub says it expires, and token_soon to 1 when
# that day is two weeks away or less.
token_check() {
  local out status when soon
  token_expiry="" token_soon=0
  out="$(GH_TOKEN="$1" gh api "repos/${GITHUB_REPOSITORY}" --include --jq .full_name 2>/dev/null | tr -d '\r')" || true
  status="$(printf '%s\n' "$out" | sed -n '1s|^HTTP/[0-9.]* \([0-9]*\).*|\1|p')"
  case "$status" in
    401)
      echo "::error::GitHub refused KNOWLEDGE_SYNC_TOKEN (HTTP 401): the token has expired, was revoked or was set wrong. Make a new one as the sidecar's references/automation.md says, and set it in the knowledge-sync Environment."
      return 1 ;;
    403|404)
      echo "::error::KNOWLEDGE_SYNC_TOKEN cannot read ${GITHUB_REPOSITORY} (HTTP $status). Give the token this repository, with Contents, Pull requests and Workflows set to read and write."
      return 1 ;;
  esac
  [[ "$1" == github_pat_* || "$1" == ghp_* ]] || return 0
  when="$(printf '%s\n' "$out" | sed -n 's/^[Gg]it[Hh]ub-[Aa]uthentication-[Tt]oken-[Ee]xpiration: *//p')"
  when="${when%% *}"
  [[ "$when" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 0
  token_expiry="$when"
  # The date two weeks from now, by BSD date, as on macOS, or by GNU date.
  soon="$(date -u -v+14d +%F 2>/dev/null || date -u -d '+14 days' +%F 2>/dev/null)" || return 0
  [[ "$soon" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 0
  (( 10#${when//-/} > 10#${soon//-/} )) || token_soon=1
}

# The `publish` job, with the token: commit the staged change, push the
# branch, and open or refresh the pull request: <tag>. The body comes from
# the staged change and the default branch's checklist, never from the
# `sync` job. Without the token the run succeeds with the patches attached.
workflow_publish() {
  local tag="$1" token="${SYNC_TOKEN:-}" from="${SYNC_FROM:-}" open="${SYNC_OPEN_PR:-}" open_tag="${SYNC_OPEN_TAG:-}"
  local declined="${SYNC_DECLINED_PR:-}" lease="${SYNC_LEASE:-}" token_expiry="" token_soon=0 expiry_line=""
  local held="$RUNNER_TEMP/workflows.patch" heldmd="$RUNNER_TEMP/held.md" body="$RUNNER_TEMP/body.md"
  local subject="chore(sidecar): sync copies and skills pin from $tag"
  local bt='`' staged=1 link copies added url base changelog removed
  changelog="$(changelog_of .)"
  ! git diff --cached --quiet || staged=0
  : > "$heldmd"
  if [[ -s "$held" ]]; then
    held_section "$held" "$tag" "$staged" > "$heldmd"
    cat "$heldmd" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [[ "$staged" -eq 0 ]]; then
    echo "::notice::$tag changes nothing here but workflows, which are held for a person, so no pull request was opened."
    return 0
  fi
  if [[ -z "$token" ]]; then
    {
      echo "## No pull request opened"
      echo
      echo "This workflow opens the pull request with the secret ${bt}KNOWLEDGE_SYNC_TOKEN${bt}, which is not set in the ${bt}knowledge-sync${bt} Environment or the repository. The change is attached to this run as ${bt}sync.patch${bt}. To open it by hand, run ${bt}.lokf/scripts/knowledge-sync.sh --pr $tag${bt} in a clone; to let the workflow open it, set the secret as the sidecar's references/automation.md says."
    } >> "$GITHUB_STEP_SUMMARY"
    echo "::warning::KNOWLEDGE_SYNC_TOKEN is not set, so no pull request was opened; the patch is attached to this run."
    return 0
  fi
  token_check "$token" || return 1
  if [[ -n "$token_expiry" ]]; then
    expiry_line="${bt}KNOWLEDGE_SYNC_TOKEN${bt} expires on $token_expiry."
    if [[ "$token_soon" -eq 1 ]]; then
      expiry_line="**$expiry_line** Make a new one before then, as the sidecar's references/automation.md says."
      echo "::warning::KNOWLEDGE_SYNC_TOKEN expires on $token_expiry; make a new one before then."
    fi
    { echo; echo "$expiry_line"; } >> "$GITHUB_STEP_SUMMARY"
  fi
  link="$repo_url/blob/$tag/CHANGELOG.md"
  [[ -z "$from" || "$from" == "$tag" ]] || link="$repo_url/compare/$from...$tag"
  # The copies are the staged files other than the changelog, the pin's
  # and the README, where the sync writes one line.
  copies="$(git -c core.quotePath=false diff --cached --name-status | awk -F'\t' -v p="$pyproject" -v l="$lock" -v c="$changelog" -v r="$readme" '$1 == "M" && $2 != c && $2 != p && $2 != l && $2 != r { print $2 }')"
  added="$(git -c core.quotePath=false diff --cached --name-status | awk -F'\t' '$1 == "A" { print $2 }')"
  {
    if [[ -n "$from" && "$from" != "$tag" ]]; then
      echo "Brings the sidecar copies and the skills pin of this repository to Knowledge Trust Ladder [$tag]($link), from $from."
    else
      echo "Brings the sidecar copies and the skills pin of this repository to Knowledge Trust Ladder [$tag]($link)."
    fi
    if [[ -n "$open" ]]; then
      echo
      echo "**Refreshed on $(date -u +%Y-%m-%d).** This pull request proposed ${open_tag:-an earlier release} before. This run replaced its commits with a sync to $tag, so read the diff again."
    fi
    if [[ -n "$copies" ]]; then
      echo; echo "The sync writes the release's copy over these files. The sync job's summary on the run's page names any that held a local edit:"; echo
      printf '%s\n' "$copies" | sed "s/.*/- ${bt}&${bt}/"
    fi
    if [[ -n "$added" ]]; then
      echo; echo "Added, because a file here needs it:"; echo
      printf '%s\n' "$added" | sed "s/.*/- ${bt}&${bt}/"
    fi
    if ! git diff --cached --quiet -- "$readme"; then
      echo; echo "In ${bt}$readme${bt}, the sync changes one line, the link to LOKF's schema for a reader without Python. The rest of the file is this repository's own."
    fi
    echo
    if [[ -n "$from" && "$from" != "$tag" ]]; then
      echo "The skills pin, ${bt}ktl${bt} in ${bt}$pyproject${bt}, moves from $from to $tag, and ${bt}$lock${bt} holds the hashes uv resolved for it in this run."
    elif [[ -z "$(git show "HEAD:$pyproject" 2>/dev/null | pinned)" ]]; then
      echo "The skills pin, ${bt}ktl${bt} in ${bt}$pyproject${bt}, is added at $tag, since the file pinned no release before, and ${bt}$lock${bt} holds the hashes uv resolved for it in this run."
    else
      echo "The skills pin, ${bt}ktl${bt} in ${bt}$pyproject${bt}, is at $tag already."
    fi
    if [[ -s "$heldmd" ]]; then
      echo
      cat "$heldmd"
    fi
    echo
    echo "This repository's own checks run on this pull request, on the synced copies, with a read-only token. A failure there is a bundle to fix in this pull request, or the gate fails on it after the merge."
    echo
    if [[ ! -f "$changelog" ]]; then
      echo "There is no $changelog here, so no entry was written."
    elif git diff --cached --quiet -- "$changelog"; then
      echo "$changelog is unchanged: it has the entry already, or it has no Unreleased heading, in which case add the entry by hand."
    else
      # An apply step from before this copy leaves the patch's copy of the
      # script in the checkout, so this code may follow an apply step that
      # took out a line that no sync wrote.
      removed=" $(removed_lines "$changelog" | cut -f1 | sort -u | tr '\n' ' ')"
      case "$removed" in
        *" other "*) echo "$changelog has the entry under its Unreleased heading. **The patch also takes lines out of $changelog that no sync wrote, so read that file's diff before you merge.**" ;;
        *" own "*) echo "$changelog has the entry under its Unreleased heading, where it replaces what earlier syncs wrote." ;;
        *) echo "$changelog has the entry under its Unreleased heading and Changed." ;;
      esac
    fi
    if [[ -n "$expiry_line" ]]; then
      echo
      echo "$expiry_line"
    fi
    echo
    if [[ -n "$declined" ]]; then
      echo "Pull request #$declined proposed this release and was closed without merging. A person started this run, so it proposes the release again."
      echo
    fi
    git show HEAD:.github/PULL_REQUEST_TEMPLATE/knowledge-sync.md 2>/dev/null || true
  } > "$body"
  # Commit as the bot, as the AI covenant asks of a repository's automation,
  # with no trailer. The read step finds its own commits by this name, so it
  # overrides any identity the runner sets.
  git checkout --quiet -b "$sync_branch"
  GIT_AUTHOR_NAME="$bot" GIT_AUTHOR_EMAIL="$bot@users.noreply.github.com" \
    GIT_COMMITTER_NAME="$bot" GIT_COMMITTER_EMAIL="$bot@users.noreply.github.com" \
    git commit --quiet -m "$subject"
  # A refresh writes over the last run's commits. An empty lease means the
  # branch must not exist yet. GitHub masks the token in the push address.
  local address="https://x-access-token:${token}@${GITHUB_SERVER_URL#https://}/${GITHUB_REPOSITORY}.git" tip
  if ! git push --quiet --force-with-lease="refs/heads/$sync_branch:$lease" "$address" "HEAD:refs/heads/$sync_branch"; then
    # The lease refuses a push only when the branch moved, so a branch still
    # at the commit this run read means GitHub refused the push itself.
    if ! tip="$(git ls-remote "$address" "refs/heads/$sync_branch")"; then
      echo "::error::The push was refused. Either the branch moved since this run read it, or KNOWLEDGE_SYNC_TOKEN lacks Contents set to read and write on this repository."
    elif [[ "${tip%%[[:space:]]*}" == "$lease" ]]; then
      echo "::error::KNOWLEDGE_SYNC_TOKEN most likely lacks write access to ${GITHUB_REPOSITORY}: GitHub refused the push, and the $sync_branch branch has not moved since this run read it. Give the token this repository, with Contents, Pull requests and Workflows set to read and write. GitHub's own reason is above."
    else
      echo "::error::The push was refused, since the $sync_branch branch moved after this run read it, and the lease keeps what was pushed there. The next run reads the branch again."
    fi
    return 1
  fi
  if [[ -n "$open" ]]; then
    GH_TOKEN="$token" gh pr edit "$open" --title "$subject" --body-file "$body" >/dev/null
    url="$(GH_TOKEN="$token" gh pr view "$open" --json url --jq .url)"
    echo "Refreshed $url"
  else
    base="$(GH_TOKEN="$token" gh api "repos/${GITHUB_REPOSITORY}" --jq .default_branch)"
    url="$(GH_TOKEN="$token" gh pr create --title "$subject" --body-file "$body" --head "$sync_branch" --base "$base")"
    echo "Opened $url"
  fi
  { echo; echo "Pull request: $url"; } >> "$GITHUB_STEP_SUMMARY"
}

# One step of knowledge-sync.yaml: <step> [<tag>].
workflow_step() {
  local step="$1" tag="$2" name
  for name in GITHUB_OUTPUT GITHUB_STEP_SUMMARY GITHUB_REPOSITORY GITHUB_SERVER_URL RUNNER_TEMP; do
    [[ -n "${!name:-}" ]] || die "--workflow runs as a step of knowledge-sync.yaml, and $name is not set"
  done
  [[ -n "$tag" || "$step" == read ]] || die "--workflow $step needs the tag the run syncs to"
  # A new release may not be in every cache of the index yet.
  export KNOWLEDGE_SYNC_INDEX_WAIT="${KNOWLEDGE_SYNC_INDEX_WAIT:-600}"
  case "$step" in
    read) workflow_read "$tag" ;;
    sync) workflow_sync "$tag" ;;
    lock) workflow_lock "$tag" ;;
    apply) workflow_apply "$tag" ;;
    publish) workflow_publish "$tag" ;;
    *) die "--workflow takes read, sync, lock, apply or publish, not '$step'" ;;
  esac
}

main() {
  local host="" source="" tag="" changed_out="" report_out="" diff_out="" out
  local apply="" held="" step=""
  local branch_mode=0 commit=0 push=0 pr=0 checks=1 in_place=0 dry=0 versions=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --host) [[ $# -ge 2 ]] || usage; host="$2"; shift 2 ;;
      --source) [[ $# -ge 2 ]] || usage; source="$2"; shift 2 ;;
      --in-place) in_place=1; shift ;;
      --dry-run) dry=1; shift ;;
      --diff) [[ $# -ge 2 ]] || usage; diff_out="$2"; shift 2 ;;
      --branch) branch_mode=1; shift ;;
      --commit) commit=1; branch_mode=1; shift ;;
      --push) push=1; commit=1; branch_mode=1; shift ;;
      --pr) pr=1; push=1; commit=1; branch_mode=1; shift ;;
      --changed) [[ $# -ge 2 ]] || usage; changed_out="$2"; shift 2 ;;
      --report) [[ $# -ge 2 ]] || usage; report_out="$2"; shift 2 ;;
      --no-checks) checks=0; shift ;;
      --versions) versions=1; shift ;;
      --apply) [[ $# -ge 2 ]] || usage; apply="$2"; shift 2 ;;
      --held) [[ $# -ge 2 ]] || usage; held="$2"; shift 2 ;;
      --workflow) [[ $# -ge 2 ]] || usage; step="$2"; shift 2 ;;
      -h|--help) usage ;;
      -*) echo "knowledge-sync: unknown option $1" >&2; usage ;;
      *) [[ -z "$tag" ]] || usage; tag="$1"; shift ;;
    esac
  done
  # Only the workflow's read step may come with no tag: it finds the newest.
  [[ -n "$tag" || "$step" == read || "$versions" -eq 1 ]] || usage
  [[ "$versions" -eq 0 || ( -z "$tag" && -z "$step" && -z "$apply" ) ]] || usage
  if [[ "$tag" == latest && ( -n "$step" || -n "$apply" ) ]]; then
    die "--workflow and --apply take the release itself, as vMAJOR.MINOR.PATCH"
  fi
  if [[ -n "$tag" && "$tag" != latest && ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    [[ -z "$step" ]] || echo "::error::'$tag' is not a release tag (vMAJOR.MINOR.PATCH)."
    die "'$tag' is not a release tag (vMAJOR.MINOR.PATCH); a branch or a commit would let unreleased instructions into this host"
  fi
  local version="${tag#v}"
  if [[ "$branch_mode" -eq 1 && ( "$in_place" -eq 1 || "$dry" -eq 1 ) ]]; then
    die "--branch, --commit, --push and --pr work on a branch for git to show; --in-place and --dry-run do not"
  fi

  # The host: --host, or the nearest parent holding .lokf/.
  if [[ -z "$host" ]]; then
    local d; d="$(pwd -P)"; host="$d"
    while [[ "$d" != "/" ]]; do
      if [[ -d "$d/.lokf" ]]; then host="$d"; break; fi
      d="$(dirname "$d")"
    done
  fi
  host="$(cd "$host" 2>/dev/null && pwd -P)" || die "no such directory: $host"
  if [[ ! -d "$host/.lokf" ]]; then
    echo "   no .lokf/ in $host: not a sidecar host; skipped" >&2
    return 1
  fi
  # Git shows the diff for review where the host is a work tree and .lokf/
  # is tracked. Elsewhere the sync works in place and writes the diff to a
  # file. The ignore rules are asked about a file: git says a folder is not
  # ignored when the rule names its contents, as `.lokf/*` does.
  local has_git=0 ignored=0
  if git -C "$host" rev-parse --is-inside-work-tree >/dev/null 2>&1; then has_git=1; fi
  if [[ "$has_git" -eq 1 ]] && git -C "$host" check-ignore -q "$pyproject" 2>/dev/null; then ignored=1; fi
  if [[ "$has_git" -eq 0 && ( -n "$step" || -n "$apply" ) ]]; then
    echo "   $host is not a git work tree, and --workflow and --apply work on a checkout; skipped" >&2
    return 1
  fi
  if [[ -n "$step" ]]; then
    cd "$host"
    workflow_step "$step" "$tag"
    return
  fi
  if [[ -n "$apply" ]]; then
    [[ -n "$held" ]] || die "--apply needs --held <file>"
    apply="$(cd "$(dirname "$apply")" && pwd -P)/$(basename "$apply")"
    held="$(cd "$(dirname "$held")" && pwd -P)/$(basename "$held")"
    ( cd "$host" && apply_patch "$apply" "$held" "$tag" )
    return
  fi
  # --diff's file is written only when the sync changes something, so a
  # second run keeps the first run's record.
  for out in "$changed_out" "$report_out"; do
    [[ -z "$out" ]] || : > "$out"
  done
  if [[ ( "$has_git" -eq 0 || "$ignored" -eq 1 ) && "$in_place" -eq 0 && "$dry" -eq 0 && "$versions" -eq 0 ]]; then
    local why=".lokf/ is gitignored in $host"
    [[ "$has_git" -eq 1 ]] || why="$host is not a git work tree"
    if [[ "$branch_mode" -eq 1 ]]; then
      echo "   $why, so a branch would show none of the sync: run with --in-place, which writes the diff to a file; skipped" >&2
      return 1
    fi
    echo "   in place $why, so git shows no diff of the sync; the diff goes to a file"
    in_place=1
  fi

  # The pin: the sync moves it, and adds it to a sidecar from before it.
  local old_version="" pin_added=0
  [[ -f "$host/$pyproject" ]] || die "no $pyproject in $host; ktl-sidecar's Step 1 lays it down"
  old_version="$(pinned "$host/$pyproject")"
  local old_pin=""
  [[ -z "$old_version" ]] || old_pin="v$old_version"
  command -v uv >/dev/null 2>&1 || die "uv is not installed, and the sync reads the release through it: https://docs.astral.sh/uv/"
  if [[ -n "$source" ]]; then
    source="$(cd "$source" 2>/dev/null && pwd -P)" || die "no such directory: $source"
  fi
  # Where uv finds packages: the host's settings, or --source alone.
  local from=()
  [[ -z "$source" ]] || from=(--no-index --find-links "$source")
  # The newest release the index has for the oldest Python the host allows,
  # as a tag, or nothing where the index does not answer or names none. uv
  # runs in .lokf/ to use the host's index settings, as it does to lock the
  # pin.
  newest() {
    local found python
    python="$(for_python "$host/$pyproject")"
    found="$(cd "$host/.lokf" && echo ktl | uv pip compile --quiet --no-deps --no-header --no-annotate ${python:+"$python"} ${from[@]+"${from[@]}"} - 2>/dev/null | sed -n 's/^ktl==//p' | sed -n 1p)" || true
    if [[ "$found" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo "v$found"; fi
  }
  local latest=""
  latest="$(newest)"
  # --versions: the three releases a person weighs before a sync. A copy of
  # the script under a skill's templates/ came with the release their
  # pyproject.toml pins, and the host's own copy with the release it is at.
  if [[ "$versions" -eq 1 ]]; then
    local beside came=""
    beside="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd -P)/pyproject.toml"
    [[ ! -f "$beside" ]] || came="$(pinned "$beside")"
    if [[ -n "$old_pin" ]]; then echo "   installed $old_pin: the ktl pin in $pyproject"; else echo "   installed none: $pyproject pins no ktl, so the sidecar predates the pin"; fi
    if [[ "$beside" -ef "$host/$pyproject" ]]; then
      echo "   bundled   ${old_pin:-none}: this copy of the script is the host's own, from the release it is at"
    elif [[ -n "$came" ]]; then
      echo "   bundled   v$came: the release this copy of the script came with, by the ktl pin of its templates"
    else
      echo "   bundled   unknown: no pyproject.toml beside this copy of the script names its release"
    fi
    if [[ -n "$latest" ]]; then
      echo "   latest    $latest: the newest release this host can take from the index uv reads; \`knowledge-sync.sh latest\` syncs to it"
    else
      echo "   latest    unknown: the index uv reads did not answer, so a release newer than these may exist"
    fi
    return 0
  fi
  if [[ "$tag" == latest ]]; then
    [[ -n "$latest" ]] || die "the newest release could not be read from the index uv reads; name the release, as vMAJOR.MINOR.PATCH"
    tag="$latest"
    version="${tag#v}"
    echo "   latest   $tag is the newest release this host can take from the index uv reads"
  elif [[ -n "$latest" && "$latest" != "$tag" && "$(printf '%s\n%s\n' "$latest" "$tag" | sort -V | sed -n '$p')" == "$latest" ]]; then
    # The tag may be the release a skill came with, and not the newest.
    echo "   newer    $latest is the newest release this host can take from the index uv reads, and this sync is to $tag; \`knowledge-sync.sh latest\` syncs to the newest"
  fi
  if [[ -z "$old_version" ]]; then
    pin_added=1
    echo "   pin      none in $pyproject, so the sidecar predates the pin; this sync adds it at $tag"
  fi
  work="$(mktemp -d)"
  trap cleanup EXIT

  # The branch starts from origin's default branch and tracks nothing, so a
  # plain push goes to a branch of the same name. In place, only the sync's
  # own files need to be as committed, so the diff is the sync's alone. The
  # README is the host's but for one line, and the diff is taken from the
  # file as it stands, so it may hold changes of its own. The commands
  # printed for the commit then stage its link alone.
  local dirty readme_edited=0
  if [[ "$dry" -eq 1 ]]; then
    :
  elif [[ "$in_place" -eq 0 ]]; then
    if [[ -n "$(git -C "$host" status --porcelain --untracked-files=no)" ]]; then
      echo "   uncommitted changes in $host: commit or stash them first, so the diff left for review is the sync's alone, or run with --in-place, which leaves them alone and writes the sync's diff to a file; skipped" >&2
      return 1
    fi
  elif [[ "$has_git" -eq 1 ]]; then
    # git names each path from the top of the work tree, which may be above
    # the host. The site's files are the sync's only in the folder that
    # holds site.toml, and never the ones the host owns.
    local status_lines prefix site_now
    prefix="$(git -C "$host" rev-parse --show-prefix)"
    site_now="$(site_of "$host")"
    status_lines="$(git -C "$host" -c core.quotePath=false status --porcelain --untracked-files=no | sed 's/^.. //; s/.* -> //' \
      | awk -v p="$prefix" 'p == "" { print; next } index($0, p) == 1 { print substr($0, length(p) + 1) }' \
      | SITE="$site_now" ANY="$site_paths" OWNED="$owned_paths" awk '$0 ~ ENVIRON["ANY"] && (ENVIRON["SITE"] == "" || index($0, ENVIRON["SITE"] "/") != 1 || $0 ~ ENVIRON["OWNED"]) { next } { print }')"
    dirty="$({ printf '%s\n' "$status_lines" | grep -E "$sync_paths" | grep -vxF -- "$readme"; printf '%s\n' "$status_lines" | grep -xF -- "$(changelog_of "$host")"; } 2>/dev/null | sort -u || true)"
    if [[ -n "$dirty" ]]; then
      echo "   uncommitted changes to the sync's own files in $host: commit or stash them first, so the diff is the sync's alone; skipped:" >&2
      printf '%s\n' "$dirty" | sed 's/^/      /' >&2
      return 1
    fi
    if grep -qxF -- "$readme" <<< "$status_lines"; then readme_edited=1; fi
  fi
  local branch="sync-$tag" base="" previous=""
  if [[ "$branch_mode" -eq 1 ]]; then
    git -C "$host" fetch --quiet origin 2>/dev/null || true
    base="$(git -C "$host" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [[ -z "$base" ]]; then
      local candidate
      for candidate in origin/main origin/master main master; do
        if git -C "$host" rev-parse -q --verify "$candidate^{commit}" >/dev/null; then base="$candidate"; break; fi
      done
    fi
    if [[ -z "$base" ]]; then
      echo "   no default branch to start from (origin/HEAD, main or master); skipped" >&2
      return 1
    fi
    if git -C "$host" rev-parse -q --verify "refs/heads/$branch" >/dev/null || git -C "$host" rev-parse -q --verify "refs/remotes/origin/$branch" >/dev/null; then
      echo "   $branch already exists in $host, or on its origin: finish it, or delete it, first; skipped" >&2
      return 1
    fi
    previous="$(git -C "$host" symbolic-ref --quiet --short HEAD 2>/dev/null || git -C "$host" rev-parse HEAD)"
    if ! git -C "$host" switch --quiet --no-track -c "$branch" "$base"; then
      echo "   could not start $branch from $base (git said why above); skipped" >&2
      return 1
    fi
    echo "   branch   $branch, from $base"
    # Read the pin again: the default branch may hold another.
    old_version="$(pinned "$host/$pyproject")"
    old_pin=""
    if [[ -z "$old_version" ]]; then
      [[ "$pin_added" -eq 1 ]] || echo "   pin      none in $pyproject on $base, so the sidecar predates the pin; this sync adds it at $tag"
      pin_added=1
    else
      pin_added=0; old_pin="v$old_version"
    fi
  fi

  # The pin's files: the host's, or in a dry run a copy of them and of the
  # uv settings beside them, so uv resolves as it does in .lokf/ and the
  # host's files stay as they are.
  local proj="$host/.lokf"
  plain_file "$host/$pyproject"
  plain_file "$host/$lock"
  if [[ "$dry" -eq 1 ]]; then
    proj="$work/dry"
    mkdir -p "$proj"
    local f
    for f in pyproject.toml uv.lock uv.toml .python-version; do
      [[ ! -f "$host/.lokf/$f" ]] || cp "$host/.lokf/$f" "$proj/$f"
    done
  fi

  # Install one release as data: <requirements file> <folder>. --no-build
  # takes wheels only, since a build runs the release's code; --no-deps keeps
  # it to one package. It is picked for the Python the host allows, so the
  # machine's own may be older than the release needs. uv runs in .lokf/ to
  # use the host's index settings, and checks the lock's hashes when the
  # entry has them (a --source folder's has none). With hashes, uv wants
  # every constraint pinned with ==, and reads the host's
  # constraint-dependencies as constraints, so where the settings set that
  # key uv runs from a copy of them without it. The entry is pinned and
  # installed alone, so the constraints add nothing.
  fetch() {
    local hashes=() dir="$proj" python f
    python="$(for_python "$proj/pyproject.toml")"
    grep -q -- '--hash=sha256:' "$1" && hashes=(--require-hashes)
    if [[ ${#hashes[@]} -gt 0 ]] && grep -qE '^[[:space:]]*constraint-dependencies[[:space:]]*=' "$proj/pyproject.toml" "$proj/uv.toml" 2>/dev/null; then
      dir="$work/fetch"
      mkdir -p "$dir"
      for f in pyproject.toml uv.toml; do
        [[ -f "$proj/$f" ]] || continue
        awk '
          skip { depth += gsub(/\[/, "[") - gsub(/\]/, "]"); if (depth <= 0) skip = 0; next }
          /^[ \t]*constraint-dependencies[ \t]*=/ {
            line = $0; sub(/^[^=]*=/, "", line)
            depth = gsub(/\[/, "[", line) - gsub(/\]/, "]", line)
            if (depth > 0) skip = 1
            next
          }
          { print }
        ' "$proj/$f" > "$dir/$f"
      done
    fi
    (cd "$dir" && uv pip install --quiet --no-deps --no-build ${python:+"$python"} ${hashes[@]+"${hashes[@]}"} ${from[@]+"${from[@]}"} --target "$2" -r "$1")
  }

  # The release the host pins today, from its current lock, to tell a local
  # edit from the release's change. Unreadable, every change counts as the
  # release's, and the report says so.
  local old_dir="" req
  if [[ -n "$old_version" && "$old_version" != "$version" ]]; then
    req="$work/old.txt"
    locked "$proj" > "$req"
    if [[ -n "$source" && ! -s "$req" ]]; then printf 'ktl==%s\n' "$old_version" > "$req"; fi
    if grep -q "^ktl==$old_version\\b" "$req" && fetch "$req" "$work/old" >/dev/null 2>&1; then
      old_dir="$work/old"
    fi
  fi

  # Move the pin and lock it. Until the manifest is checked, a stop undoes it.
  mkdir -p "$work/undo"
  [[ ! -f "$proj/uv.lock" ]] || cp "$proj/uv.lock" "$work/undo/uv.lock"
  cp "$proj/pyproject.toml" "$work/undo/pyproject.toml"
  [[ "$dry" -eq 1 ]] || undo_host="$host"
  if [[ "$branch_mode" -eq 1 ]]; then undo_previous="$previous"; undo_branch="$branch"; fi
  local said
  if [[ "$old_version" != "$version" ]]; then
    set_pin "$proj/pyproject.toml" "$version"
  fi
  echo "   locking  ktl==$version"
  if ! said="$(lock_pin "$proj" ${from[@]+"${from[@]}"})"; then
    if grep -qF "no version of ktl==" <<< "$said"; then
      die "no release $tag of ktl on the index: publish the release first, then sync (that order is the point)"
    elif grep -qF "ktl was not found" <<< "$said"; then
      die "the index this host's uv settings name has no ktl package, or could not be read; name an index that mirrors PyPI in .lokf/pyproject.toml or uv.toml"
    elif grep -qE "ktl==$version (requires|depends on) Python" <<< "$(tr -s '[:space:]' ' ' <<< "$said")"; then
      die "$tag needs a later Python than this host allows: requires-python is $(floor_value "$proj/pyproject.toml") in $pyproject. Sync to \`latest\` first, the newest release this host can take, or raise that line by hand"
    fi
    die "uv could not lock ktl==$version ($(printf '%s' "$said" | tr '\n' ' ' | cut -c1-300)). A private index needs its credential in UV_INDEX_KNOWLEDGE_USERNAME and UV_INDEX_KNOWLEDGE_PASSWORD"
  fi
  req="$work/new.txt"
  locked "$proj" > "$req"
  if [[ -n "$source" && ! -s "$req" ]]; then printf 'ktl==%s\n' "$version" > "$req"; fi
  if ! grep -q "^ktl==$version\\b" "$req"; then
    die "$lock names no ktl==$version after uv lock, so there is no locked release to read"
  fi
  if [[ -z "$source" ]] && ! grep -q -- '--hash=sha256:' "$req"; then
    die "$lock holds no hash for ktl==$version, so the release cannot be read at a hash a person merged"
  fi
  if ! said="$(fetch "$req" "$work/new" 2>&1)"; then
    die "ktl==$version could not be installed as data ($(printf '%s' "$said" | tr '\n' ' ' | cut -c1-300))"
  fi
  local new_dir="$work/new"
  [[ "$old_version" != "$version" ]] || old_dir="$new_dir"
  local new_t="$new_dir/$sidecar_in" old_t=""
  [[ -z "$old_dir" ]] || old_t="$old_dir/$sidecar_in"
  if [[ ! -f "$new_dir/$librarian_in" ]]; then
    die "ktl $version has no ${librarian_in#ktl/}; the librarian's install step installs that skill, so a host pinned to it fails every scheduled run"
  fi
  if [[ ! -f "$new_t/$manifest" ]]; then
    die "ktl $version has no ${sidecar_in#ktl/}/$manifest, so it predates the sync this script does; sync to a release that carries it"
  fi

  # Read the manifest as data, in the release's order. A copy path must stay
  # in the host's tree and use the templates' plain characters. An unknown
  # rule is kept to report; a line with a field missing stops the sync.
  local pairs=() titled=() chosen=() earlier_copies=() pinned_pairs=() core_pairs=() floored_pairs=() always=() needs=() unknown=() rule a b rest line former
  while IFS= read -r line; do
    line="${line%%#*}"
    read -r rule a b rest <<< "$line" || true
    [[ -n "$rule" ]] || continue
    case " $rules " in
      *" $rule "*) ;;
      *) unknown+=("$rule $a"); continue ;;
    esac
    [[ -n "$a" && -n "$b" ]] || die "$tag's $manifest has a $rule line with a field missing: $line"
    case "$rule" in
      copy|titled|pinned|core|floored|chosen)
        if [[ ! "$b" =~ ^[A-Za-z0-9._/@+-]+$ || "$b" == /* || "$b" == *..* || "$a" == /* || "$a" == *..* ]]; then
          die "$tag's $manifest names a path outside the host, or with a character no template uses: $line"
        fi
        # A copy under .git is git configuration, which can name a command.
        if [[ "/$b/" =~ /\.[Gg][Ii][Tt]/ ]]; then
          die "$tag's $manifest names a path inside a .git folder: $line"
        fi
        if [[ "$rule" == pinned ]]; then
          [[ "$b" == "$pyproject" ]] || die "$tag's $manifest has a pinned line for $b, and the sync writes the pin's lines into $pyproject alone"
          pinned_pairs+=("$a")
          continue
        fi
        if [[ "$rule" == core ]]; then
          [[ "$b" =~ $sync_paths ]] || die "$tag's $manifest has a core line for $b, a path the sync may not write"
          core_pairs+=("$a:$b")
          continue
        fi
        if [[ "$rule" == floored ]]; then
          [[ "$b" == "$readme" ]] || die "$tag's $manifest has a floored line for $b, and the sync writes the schema link into $readme alone"
          floored_pairs+=("$a:$b")
          continue
        fi
        pairs+=("$a:$b")
        [[ "$rule" != titled ]] || titled+=("$a")
        if [[ "$rule" == chosen ]]; then
          chosen+=("$a")
          for former in $rest; do
            if [[ ! "$former" =~ ^[A-Za-z0-9._/@+-]+$ || "$former" == /* || "$former" == *..* ]]; then
              die "$tag's $manifest names an earlier copy outside the host, or with a character no template uses: $line"
            fi
            earlier_copies+=("$a:$former")
          done
        fi ;;
      always) always+=("$a|$b${rest:+ $rest}") ;;
      needs) needs+=("$a:$b:${rest:-is here}") ;;
    esac
  done < "$new_t/$manifest"
  [[ ${#pairs[@]} -gt 0 ]] || die "$tag's $manifest lists nothing to sync"

  # The pinned rule: the template's floor and its lokf, rust-just and ktl
  # lines go into the host's pyproject.toml, and a line that moved means
  # the lock is written again.
  local migrated=() left=() t
  for t in ${pinned_pairs[@]+"${pinned_pairs[@]}"}; do
    [[ -f "$new_t/$t" ]] || continue
    while IFS= read -r line; do
      case "$line" in
        "wrote "*) migrated+=("${line#wrote }") ;;
        "left "*) left+=("${line#left }") ;;
      esac
    done < <(migrate_pyproject "$proj/pyproject.toml" "$new_t/$t" "$version")
  done
  # The first lock read the release from the index. This one resolves the
  # lines just written, with nothing to wait for.
  if [[ ${#migrated[@]} -gt 0 ]]; then
    echo "   locking  again, for the lines the release writes into $pyproject"
    if ! said="$(cd "$proj" && uv lock --quiet ${from[@]+"${from[@]}"} 2>&1)"; then
      die "uv could not lock $pyproject with the release's lines ($(printf '%s' "$said" | tr '\n' ' ' | cut -c1-300)); the pin and the lock are as they were${left[0]:+. The sync left this line alone, which may be why: ${left[0]}}"
    fi
  fi

  # Each file the sync writes is planned first: the bytes to write, the host
  # path, and the file whose executable bit the copy takes. The host's copy
  # as it was goes under before/ and the bytes to write under after/, for
  # the diff. The host is written once every target has been checked.
  local planned=()
  put() {
    local rel="$2"
    plain_file "$host/$rel"
    mkdir -p "$work/before/$(dirname "$rel")" "$work/after/$(dirname "$rel")"
    [[ ! -f "$host/$rel" ]] || cat "$host/$rel" > "$work/before/$rel"
    cat "$1" > "$work/after/$rel"
    [[ -z "${3:-}" || ! -x "$3" ]] || chmod +x "$work/after/$rel"
    planned+=("$rel")
  }

  # The line of a justfile that sets `schema`, up to its value.
  local schema_re='^(export[[:space:]]+)?schema[[:space:]]*:='
  # A template at a release, by default the one being synced:
  # <template> [<templates folder>].
  tpl() { cat "${2:-$new_t}/$1"; }
  # The template as the host should carry it: <template> <host copy>
  # [<templates folder>].
  rendered() {
    local t
    for t in ${titled[@]+"${titled[@]}"}; do
      if [[ "$t" == "$1" ]]; then
        head -n 1 "$2"
        tpl "$1" "${3:-}" | tail -n +2 | OWN="$(grep -m 1 -E "$schema_re" "$2" || true)" \
          awk '/^schema := / && ENVIRON["OWN"] != "" { print ENVIRON["OWN"]; next } { print }'
        return
      fi
    done
    tpl "$1" "${3:-}"
  }
  # Why the host needs a template it lacks, or nothing: <template>.
  needed() {
    local entry
    for entry in ${always[@]+"${always[@]}"}; do
      if [[ "${entry%%|*}" == "$1" ]]; then echo "ktl-sidecar's ${entry##*|} installs it on every host"; return; fi
    done
    for entry in ${needs[@]+"${needs[@]}"}; do
      local t="${entry%%:*}" rest="${entry#*:}"
      local copy="${rest%%:*}" why="${rest#*:}"
      if [[ "$t" == "$1" && ( -f "$host/$copy" || -f "$work/after/$copy" ) ]]; then echo "$copy $why"; return; fi
    done
  }
  # Where the host has its vocabulary when <template> is a chosen one and
  # the host lacks its copy at <copy>; otherwise nothing. "was:" and a path
  # is a copy under a name the template had before. Any other path is the
  # file the host's justfile names as its bundle's vocabulary, where that is
  # not <copy>. The line is read as just takes it: with or without spaces
  # around `:=`, in either kind of quotes, with a comment after the value. A
  # value the sync cannot read, such as an expression, is "?", since the
  # host may name another vocabulary there.
  chosen_elsewhere() {
    local t line named former q="'"
    for t in ${chosen[@]+"${chosen[@]}"}; do
      [[ "$t" == "$1" ]] || continue
      for former in ${earlier_copies[@]+"${earlier_copies[@]}"}; do
        if [[ "${former%%:*}" == "$1" && -f "$host/${former#*:}" ]]; then echo "was:${former#*:}"; return 0; fi
      done
      line="$(grep -m 1 -E "$schema_re" "$host/$justfile" 2>/dev/null || true)"
      [[ -n "$line" ]] || return 0
      if ! grep -q -E "${schema_re}[[:space:]]*(\"[^\"]*\"|${q}[^${q}]*${q})[[:space:]]*(#.*)?\$" <<< "$line"; then echo "?"; return 0; fi
      named="$(sed -E "s/${schema_re}[[:space:]]*(\"([^\"]*)\"|${q}([^${q}]*)${q}).*/\\3\\4/" <<< "$line")"
      while [[ "$named" == ./* ]]; do named="${named#./}"; done
      [[ -n "$named" && ".lokf/$named" != "$2" ]] && echo ".lokf/$named"
      return 0
    done
  }
  # Whether a host copy differs from its template at the host's release:
  # <host copy> <that release's copy>.
  edited_here() { [[ -n "$old_dir" ]] && ! cmp -s "$2" "$1"; }

  # What a workflow sets that the sync writes over and a repository variable
  # keeps: <host copy> <template>..., noted in `carried` as <file>, <what> and its value, with a tab between.
  # A runner is a runs-on value no template has, and a package index is a
  # UV_DEFAULT_INDEX, UV_INDEX_URL or UV_INDEX the workflow sets itself.
  local carried=()
  carry() {
    local dst="$1" copy="$2" line
    shift 2
    while IFS= read -r line; do
      [[ -z "$line" ]] || carried+=("$dst"$'\t'"$line")
    done < <(awk '
      function bare(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+#.*$/, "", s); sub(/[ \t]+$/, "", s); return s }
      FNR == 1 { mapping = 0 }
      /^[ \t]*runs-on:/ {
        line = bare($0); sub(/^runs-on:[ \t]*/, "", line)
        mapping = (line == "")
        if (mapping || line ~ /KNOWLEDGE_RUNNER/) next
        if (FILENAME != ARGV[ARGC - 1]) known[line] = 1
        else if (!(line in known) && !(line in said)) { said[line] = 1; runners = runners (runners == "" ? "" : ", ") line }
        next
      }
      mapping && /^[ \t]*(group|labels):/ {
        line = bare($0)
        if (FILENAME == ARGV[ARGC - 1] && !(line in said)) { said[line] = 1; runners = runners (runners == "" ? "" : ", ") line }
        next
      }
      { mapping = 0 }
      FILENAME == ARGV[ARGC - 1] && /^[ \t]*UV_(DEFAULT_INDEX|INDEX_URL|INDEX):/ && !/KNOWLEDGE_UV_INDEX/ { named = 1 }
      END {
        if (runners != "") print "runner\t" runners
        if (named) print "index\t"
      }' "$@" "$copy")
  }

  local copied=() same=() added=() absent=() withheld=() declined=() renamed=() pins_only=() overwrote=() pair src dst why want was elsewhere
  for pair in "${pairs[@]}"; do
    src="${pair%%:*}"; dst="${pair##*:}"
    [[ -f "$new_t/$src" ]] || continue  # a template this release did not have yet
    if [[ ! -f "$host/$dst" ]]; then
      why="$(needed "$src")"
      if [[ -z "$why" ]]; then
        absent+=("$dst")
        continue
      fi
      # A vocabulary the sidecar ships is added only where the host holds
      # it under no earlier name and the justfile names no other: a bundle
      # validates against one.
      elsewhere="$(chosen_elsewhere "$src" "$dst")"
      if [[ "$elsewhere" == was:* ]]; then
        renamed+=("$dst|${elsewhere#was:}")
        continue
      fi
      if [[ -n "$elsewhere" ]]; then
        declined+=("$dst|$elsewhere")
        continue
      fi
      # A gitignored sidecar runs no workflow, since a workflow needs the
      # bundle on a remote branch, so nothing is added outside .lokf/.
      if [[ "$ignored" -eq 1 && "$dst" != .lokf/* ]]; then
        withheld+=("$dst")
        continue
      fi
      put "$new_t/$src" "$dst" "$new_t/$src"
      added+=("$dst ($why)")
      continue
    fi
    want="$(mktemp)"
    rendered "$src" "$host/$dst" > "$want"
    if cmp -s "$want" "$host/$dst"; then
      same+=("$dst")
    else
      # The copy as the host's release wrote it, else the host's copy.
      was="$(mktemp)"
      if [[ -n "$old_t" && -f "$old_t/$src" ]]; then
        rendered "$src" "$host/$dst" "$old_t" > "$was"
      else
        cat "$host/$dst" > "$was"
      fi
      # A copy that differs only on `uses:` lines was bumped by Dependabot;
      # the template's pins win, and the report says so. A copy that is the
      # host's release's own differs because this release moved a pin, and
      # is a plain copy. awk reads the whole diff and decides, since diff
      # exits 1 and would fail a pipeline.
      if { [[ -z "$old_dir" ]] || edited_here "$host/$dst" "$was"; } \
         && awk '/^[<>]/ { if (/uses: /) pin = 1; else other = 1 } END { exit (pin && !other) ? 0 : 1 }' <(diff "$want" "$host/$dst"); then
        pins_only+=("$dst")
        copied+=("$dst")
      elif edited_here "$host/$dst" "$was"; then
        overwrote+=("$dst")
      else
        copied+=("$dst")
      fi
      case "$dst" in
        .github/workflows/*)
          if [[ -n "$old_t" && -f "$old_t/$src" ]]; then carry "$dst" "$host/$dst" "$want" "$was"; else carry "$dst" "$host/$dst" "$want"; fi ;;
      esac
      put "$want" "$dst"
      rm -f "$was"
    fi
    rm -f "$want"
  done

  # The core rule. The lock pins a lokf release, and the host's copy of LOKF
  # core is that release's file, installed as data as the ktl package is. A
  # host that lacks the copy has no domain vocabulary that imports one, and
  # gets none. The package is installed once, for the first copy the host
  # carries. A copy at the pinned version that still differs was edited
  # here, and is reported as a local edit.
  local cored=() core_edited=() core_left=() lokf_version="" lokf_dir="" lokf_why="" have_version
  for pair in ${core_pairs[@]+"${core_pairs[@]}"}; do
    src="${pair%%:*}"; dst="${pair##*:}"
    [[ -f "$host/$dst" ]] || continue
    if [[ -z "$lokf_dir$lokf_why" ]]; then
      req="$work/lokf.txt"
      locked "$proj" lokf > "$req"
      lokf_version="$(sed -nE 's/^lokf==([0-9A-Za-z.+!-]+).*/\1/p' "$req" | head -n 1)"
      if [[ -z "$lokf_version" ]]; then
        lokf_why="$lock names no lokf release"
      elif [[ -z "$source" ]] && ! grep -q -- '--hash=sha256:' "$req"; then
        lokf_why="$lock holds no hash for lokf==$lokf_version"
      elif said="$(fetch "$req" "$work/lokf" 2>&1)"; then
        lokf_dir="$work/lokf"
      else
        lokf_why="lokf==$lokf_version could not be installed as data ($(printf '%s' "$said" | tr '\n' ' ' | cut -c1-200))"
      fi
    fi
    if [[ -n "$lokf_why" ]]; then
      core_left+=("$dst: $lokf_why")
    elif [[ ! -f "$lokf_dir/$src" ]]; then
      core_left+=("$dst: lokf $lokf_version carries no $src")
    elif cmp -s "$lokf_dir/$src" "$host/$dst"; then
      same+=("$dst")
    else
      have_version="$(sed -nE 's/^version:[[:space:]]*["'"'"']?([^"'"'"'[:space:]]+).*/\1/p' "$host/$dst" | head -n 1)"
      put "$lokf_dir/$src" "$dst"
      if [[ "$have_version" == "$lokf_version" ]]; then
        core_edited+=("$dst")
      else
        cored+=("$dst|${have_version:-another release}|$lokf_version")
      fi
    fi
  done

  # The floored rule. The README links LOKF's schema, for a reader without
  # Python, at the commit tagged with the lokf floor. Where the host's floor
  # is the release's once the pinned rule has run, a link that is not the
  # template's gets the template's line, and the rest of the file stays the
  # host's, line endings too. The line goes only over a list item of its
  # own, as the template's is. Only a person can look up the commit for
  # another floor, so a link that does not name that floor's commit is
  # reported, and so is a link beside a lokf line the floor cannot be read
  # from.
  local linked=() link_left=() t_floor h_floor t_line hits at h_line h_ref nl fault
  h_floor="$(lokf_floor "$proj/pyproject.toml")"
  for pair in ${floored_pairs[@]+"${floored_pairs[@]}"}; do
    src="${pair%%:*}"; dst="${pair##*:}"
    [[ -f "$host/$dst" && -f "$new_t/$src" && ${#pinned_pairs[@]} -gt 0 ]] || continue
    t_floor="$(lokf_floor "$new_t/${pinned_pairs[0]}")"
    t_line="$(grep -E "$schema_link_re" "$new_t/$src" || true)"
    # Check 11b of the skills' contract holds the template to this line.
    if [[ "$t_line" == *$'\n'* ]] || ! floored_line "$t_line" "$t_floor"; then continue; fi
    if [[ -L "$host/$dst" ]]; then
      link_left+=("$dst: it is a link, and the sync writes plain files alone")
      continue
    fi
    hits="$(grep -nE "$schema_link_re" "$host/$dst" || true)"
    [[ -n "$hits" ]] || continue
    if [[ "$hits" == *$'\n'* ]]; then
      link_left+=("$dst: it links LOKF's schema more than once, and the sync writes one link")
      continue
    fi
    at="${hits%%:*}"; h_line="${hits#*:}"; h_line="${h_line%$'\r'}"
    h_ref="$(link_ref "$h_line")"
    if [[ "$h_floor" != "$t_floor" ]]; then
      # The host's own floor, above the release's, or a lokf line the pinned
      # rule left alone and reported.
      if [[ -z "$h_floor" ]]; then
        link_left+=("$dst: the sync cannot read the lokf floor from $pyproject, whose lokf line is not written as the template writes it, so check that the link names the commit tagged with the floor, as ktl-librarian's references/audit.md shows")
      elif ! { [[ "$h_ref" =~ ^[0-9a-f]{40}$ ]] && names_release "$h_line" "$h_floor"; }; then
        link_left+=("$dst: the lokf floor here is $h_floor and the release's is $t_floor, so move the link to the commit tagged v$h_floor, as ktl-librarian's references/audit.md shows")
      fi
      continue
    fi
    if [[ "$h_ref" == "$(link_ref "$t_line")" ]] && names_release "$h_line" "$t_floor"; then continue; fi
    fault="$(link_fault "$h_line")"
    if [[ -n "$fault" ]]; then
      link_left+=("$dst: $fault, so move the link to the commit tagged v$t_floor, as ktl-librarian's references/audit.md shows")
      continue
    fi
    nl=1; [[ -z "$(tail -c 1 "$host/$dst")" ]] || nl=0
    LINE="$t_line" awk -v n="$at" -v nl="$nl" '
      NR > 1 { print prev }
      { prev = $0 }
      FNR == n { cr = sub(/\r$/, "", prev); prev = ENVIRON["LINE"] (cr ? "\r" : "") }
      END { printf "%s", prev; if (nl) print "" }' "$host/$dst" > "$work/floored.md"
    put "$work/floored.md" "$dst"
    linked+=("$dst|$t_floor")
  done

  # The site: every template is synced, and a missing one added.
  local website=0 site rel skip o new_w="$new_dir/$website_in" old_w=""
  [[ -z "$old_dir" ]] || old_w="$old_dir/$website_in"
  site="$(site_of "$host")"
  if [[ -n "$site" && -d "$new_w/website" ]]; then
    website=1
    while IFS= read -r rel; do
      # The same plain set as --apply's.
      if [[ ! "$rel" =~ $plain_path ||"/$rel/" =~ /\.[Gg][Ii][Tt]/ || "/$rel/" == */../* ]]; then
        die "$tag's website templates hold a path a host may not carry: $rel"
      fi
      skip=0; for o in "${website_owned[@]}"; do [[ "$rel" == "$o" ]] && skip=1; done
      [[ "$skip" -eq 1 ]] && continue
      dst="$site/$rel"; [[ "$rel" == gitignore ]] && dst="$site/.gitignore"
      if [[ ! -f "$host/$dst" ]]; then
        put "$new_w/website/$rel" "$dst" "$new_w/website/$rel"
        added+=("$dst (the site cannot build without it)")
      elif cmp -s "$new_w/website/$rel" "$host/$dst"; then
        same+=("$dst")
      else
        if [[ -n "$old_w" && -f "$old_w/website/$rel" ]] && ! cmp -s "$old_w/website/$rel" "$host/$dst"; then
          overwrote+=("$dst")
        else
          copied+=("$dst")
        fi
        put "$new_w/website/$rel" "$dst" "$new_w/website/$rel"
      fi
    done < <(cd "$new_w/website" && find . -type f ! -path '*/__pycache__/*' | sed 's#^\./##' | LC_ALL=C sort)
    local wsrc="github/knowledge-website.yaml" wdst=".github/workflows/knowledge-website.yaml"
    if [[ -f "$new_w/$wsrc" ]]; then
      if [[ ! -f "$host/$wdst" ]]; then
        absent+=("$wdst")
      elif cmp -s "$new_w/$wsrc" "$host/$wdst"; then
        same+=("$wdst")
      else
        if [[ -n "$old_w" && -f "$old_w/$wsrc" ]] && ! cmp -s "$old_w/$wsrc" "$host/$wdst"; then
          overwrote+=("$wdst")
        else
          copied+=("$wdst")
        fi
        if [[ -n "$old_w" && -f "$old_w/$wsrc" ]]; then carry "$wdst" "$host/$wdst" "$new_w/$wsrc" "$old_w/$wsrc"; else carry "$wdst" "$host/$wdst" "$new_w/$wsrc"; fi
        put "$new_w/$wsrc" "$wdst"
      fi
    fi
  fi

  # Host files where the templates go that the manifest does not name: a
  # template the release dropped or renamed, or the host's own. Reported.
  local unlisted=() known=" " f
  while IFS= read -r line; do
    line="${line%%#*}"
    read -r rule a b rest <<< "$line" || true
    [[ -z "$b" ]] || known+="$b "
  done < "$new_t/$manifest"
  known+=".github/workflows/knowledge-website.yaml "
  while IFS= read -r f; do
    case "$known" in *" $f "*) ;; *) unlisted+=("$f") ;; esac
  done < <(cd "$host" && find .lokf/scripts .github/workflows -maxdepth 1 -type f \( -name 'knowledge-*.sh' -o -name 'knowledge-*.py' -o -name 'knowledge-*.yaml' -o -name 'knowledge-*.yml' \) 2>/dev/null | sed 's#^\./##' | LC_ALL=C sort)

  # Whether the pin's two files changed: the version, a line the release
  # writes, or a lock uv wrote again. Compared with the copies kept before
  # the pin moved, since git may not see the files.
  local pin_moved=0 lock_files=() pin_line
  for f in pyproject.toml uv.lock; do
    if [[ ! -f "$work/undo/$f" ]] || ! cmp -s "$work/undo/$f" "$proj/$f"; then
      lock_files+=(".lokf/$f")
      mkdir -p "$work/before/.lokf" "$work/after/.lokf"
      [[ ! -f "$work/undo/$f" ]] || cp "$work/undo/$f" "$work/before/.lokf/$f"
      cp "$proj/$f" "$work/after/.lokf/$f"
    fi
  done
  [[ "$old_version" == "$version" ]] || pin_moved=1

  # Every target is checked, so the pin's files stay and the copies are
  # written. Where git shows no diff, or --diff asks for one, a stop from
  # here on still leaves the diff of what was written. In place, the file
  # is under .lokf/.cache/, which the sidecar's .gitignore lists, under a
  # name no earlier run has used.
  undo_host=""
  if [[ ${#planned[@]} -gt 0 || ${#lock_files[@]} -gt 0 ]]; then
    if [[ -z "$diff_out" && "$in_place" -eq 1 && "$dry" -eq 0 ]]; then
      mkdir -p "$host/.lokf/.cache"
      diff_out="$host/.lokf/.cache/knowledge-sync-$tag.diff"
      local nth=2
      while [[ -e "$diff_out" ]]; do diff_out="$host/.lokf/.cache/knowledge-sync-$tag-$nth.diff"; nth=$((nth + 1)); done
    fi
    if [[ -n "$diff_out" && "$dry" -eq 0 ]]; then record_to="$diff_out"; record_host="$host"; fi
  fi
  if [[ "$dry" -eq 0 ]]; then
    for rel in ${planned[@]+"${planned[@]}"}; do
      mkdir -p "$(dirname "$host/$rel")"
      cat "$work/after/$rel" > "$host/$rel"
      [[ ! -x "$work/after/$rel" ]] || chmod +x "$host/$rel"
    done
  fi

  for f in ${copied[@]+"${copied[@]}"}; do echo "   copied   $f"; done
  for f in ${overwrote[@]+"${overwrote[@]}"}; do echo "   local    $f differed from its template at $old_pin, a local edit; the copy from $tag is written over it"; done
  for f in ${carried[@]+"${carried[@]}"}; do
    case "$f" in
      *$'\t'runner$'\t'*) echo "   local    ${f%%$'\t'*} named a runner of its own (${f##*$'\t'}), which the copy from $tag does not; the repository variable KNOWLEDGE_RUNNER keeps one over a sync, as a label or as JSON such as {\"group\": \"<name>\"}" ;;
      *) echo "   local    ${f%%$'\t'*} named a package index of its own, which the copy from $tag does not; the repository variable KNOWLEDGE_UV_INDEX keeps one over a sync" ;;
    esac
  done
  for f in ${same[@]+"${same[@]}"}; do echo "   same     $f"; done
  for f in ${added[@]+"${added[@]}"}; do echo "   added    $f"; done
  for f in ${cored[@]+"${cored[@]}"}; do
    IFS='|' read -r dst was want <<< "$f"
    echo "   core     $dst: LOKF core from lokf $want, the release $lock pins, in place of the older one from $was"
  done
  for f in ${core_edited[@]+"${core_edited[@]}"}; do echo "   local    $f differed from lokf $lokf_version's lokf.yaml, a local edit; the release's file is written in its place"; done
  for f in ${core_left[@]+"${core_left[@]}"}; do echo "   core     ${f%%: *} left as it is: ${f#*: }"; done
  for f in ${linked[@]+"${linked[@]}"}; do echo "   link     ${f%%|*}: LOKF's schema at the commit tagged v${f##*|}, the lokf floor"; done
  for f in ${link_left[@]+"${link_left[@]}"}; do echo "   link     ${f%%: *} left as it is: ${f#*: }"; done
  for f in ${absent[@]+"${absent[@]}"}; do echo "   absent   $f (never installed here: ktl-sidecar's Step 5 decides, not this script)"; done
  for f in ${withheld[@]+"${withheld[@]}"}; do echo "   absent   $f (not added: .lokf/ is gitignored, and a workflow needs the bundle on a remote branch, as ktl-sidecar's Step 5 says)"; done
  for f in ${declined[@]+"${declined[@]}"}; do
    if [[ "${f##*|}" == "?" ]]; then
      echo "   absent   ${f%%|*} (not added: the sync cannot read the vocabulary that the schema line of $justfile names, and it does not add a second one)"
    else
      echo "   absent   ${f%%|*} (not added: $justfile names ${f##*|} as the bundle's vocabulary, and the sync does not add a second one)"
    fi
  done
  for f in ${renamed[@]+"${renamed[@]}"}; do echo "   absent   ${f%%|*} (not added: ${f##*|} is that vocabulary under the name it had before, and the move to the new name is the host's to make)"; done
  for f in ${pins_only[@]+"${pins_only[@]}"}; do echo "   pins     $f differed only on its action pins, which Dependabot bumped here first; the template's pins are back until the skills repository bumps them"; done
  for f in ${unknown[@]+"${unknown[@]}"}; do echo "   unknown  $f: a manifest rule this copy of knowledge-sync.sh does not know; it is left for the next sync, once the copy $tag brings is merged"; done
  for f in ${unlisted[@]+"${unlisted[@]}"}; do echo "   unlisted $f: no line of $tag's manifest names it, so the sync left it as it is"; done
  for f in ${migrated[@]+"${migrated[@]}"}; do echo "   pyproject $f"; done
  for f in ${left[@]+"${left[@]}"}; do echo "   pyproject left alone, $f"; done
  if [[ "$pin_moved" -eq 0 ]]; then
    pin_line="already $tag"
  elif [[ "$pin_added" -eq 1 ]]; then
    pin_line="added at $tag; $pyproject pinned no release before"
  elif [[ "$(printf '%s\n%s\n' "$old_version" "$version" | sort -V | tail -n 1)" == "$old_version" ]]; then
    pin_line="$old_pin back to $tag: an older release than the host had"
  else
    pin_line="$old_pin to $tag"
  fi
  echo "   pin      $pin_line"
  # Whether ktl-librarian changed between the two releases.
  local skill_line=""
  if [[ "$pin_moved" -eq 1 && -n "$old_dir" ]]; then
    local n; n="$( (diff -rq "$old_dir/ktl/skills/ktl-librarian" "$new_dir/ktl/skills/ktl-librarian" || true) | wc -l | tr -d ' ')"
    if [[ "$n" -gt 0 ]]; then skill_line="ktl-librarian changed in $n file(s) between $old_pin and $tag"; else skill_line="ktl-librarian unchanged between $old_pin and $tag"; fi
    echo "   skill    $skill_line"
  elif [[ "$pin_moved" -eq 1 && "$pin_added" -eq 1 ]]; then
    echo "   skill    no release was pinned before, so each changed copy is reported as the release's"
  elif [[ "$pin_moved" -eq 1 ]]; then
    echo "   skill    $old_pin could not be read from the lock and the index, so each changed copy is reported as the release's"
  fi
  if [[ "$website" -eq 1 ]]; then
    echo "   website  the site's copies are synced; build it there to check: bash $site/scripts/build.sh"
  fi

  if [[ ${#copied[@]} -eq 0 && ${#added[@]} -eq 0 && ${#overwrote[@]} -eq 0 && ${#cored[@]} -eq 0 && ${#core_edited[@]} -eq 0 && ${#linked[@]} -eq 0 && ${#lock_files[@]} -eq 0 ]]; then
    if [[ "$branch_mode" -eq 1 ]]; then
      git -C "$host" switch --quiet "$previous" && git -C "$host" branch --quiet -D "$branch"
      echo "   nothing to sync; back on $previous, and $branch removed"
    elif [[ "$dry" -eq 1 ]]; then
      echo "   nothing to sync; a dry run, so nothing was written"
    else
      echo "   nothing to sync"
    fi
    return 0
  fi

  # The link compares the two pins, for the report.
  local link earlier="" entry changelog_line changelog
  if [[ -n "$old_pin" && "$old_pin" != "$tag" ]]; then
    link="$repo_url/compare/$old_pin...$tag"
  else
    link="$repo_url/blob/$tag/CHANGELOG.md"
  fi
  # The changelog entry replaces what earlier syncs wrote under Unreleased.
  changelog="$(changelog_of "$host")"
  [[ ! -f "$host/$changelog" ]] || earlier="$(own_entry "$host/$changelog")"
  entry="$(entry_of "$host" "$host/$changelog" "$tag" "$old_pin")"
  local cores=()
  for f in ${cored[@]+"${cored[@]}"}; do cores+=("${f%%|*}"); done
  for f in ${core_edited[@]+"${core_edited[@]}"}; do cores+=("$f"); done
  local changed=()
  for f in ${copied[@]+"${copied[@]}"} ${overwrote[@]+"${overwrote[@]}"}; do changed+=("$f"); done
  for f in ${added[@]+"${added[@]}"}; do changed+=("${f%% (*}"); done
  for f in ${cores[@]+"${cores[@]}"}; do changed+=("$f"); done
  for f in ${linked[@]+"${linked[@]}"}; do changed+=("${f%%|*}"); done
  for f in ${lock_files[@]+"${lock_files[@]}"}; do changed+=("$f"); done
  if [[ "$ignored" -eq 1 ]]; then
    changelog_line="$changelog gets no entry: .lokf/ is gitignored, so the repository does not hold the sidecar the entry is about."
  elif [[ ! -f "$host/$changelog" ]]; then
    changelog_line="There is no $changelog here, so no entry was written."
  elif grep -qF "Knowledge Trust Ladder [$tag](" "$host/$changelog"; then
    changelog_line="$changelog already has the entry for $tag."
  else
    # Written in a copy first, so a dry run leaves the file and the diff
    # shows the entry either way.
    mkdir -p "$work/before/$(dirname "$changelog")" "$work/after/$(dirname "$changelog")"
    cat "$host/$changelog" > "$work/before/$changelog"
    cat "$host/$changelog" > "$work/after/$changelog"
    if add_entry "$work/after/$changelog" "$entry"; then
      [[ "$dry" -eq 1 ]] || cat "$work/after/$changelog" > "$host/$changelog"
      changelog_line="$changelog has the entry, under its Unreleased heading and Changed."
      [[ -z "$earlier" ]] || changelog_line="$changelog has the entry under its Unreleased heading, where it replaces what earlier syncs wrote."
      changed+=("$changelog")
    else
      rm -f "$work/before/$changelog" "$work/after/$changelog"
      changelog_line="$changelog has no Unreleased heading, so add the entry by hand:"$'\n'"   $entry"
    fi
  fi
  echo "   entry    $changelog_line"

  # The sidecar's checks, as the host's gate runs them. `set -e` is off in a
  # subshell followed by `||`, so each check records its own failure.
  local ok=1 check_lines=() status=0
  if [[ "$dry" -eq 1 ]]; then
    check_lines+=("skipped (--dry-run: nothing was written to check)")
    echo "   check    skipped (--dry-run)"
  elif [[ "$checks" -eq 1 ]]; then
    local verdicts; verdicts="$(mktemp)"
    (
      rc=0
      cd "$host/.lokf"
      if [[ -f scripts/knowledge-preflight.sh ]]; then
        echo "preflight: $(bash scripts/knowledge-preflight.sh | tail -1)"
      fi
      if command -v uv >/dev/null 2>&1; then
        # The recipe, with the just uv.lock pins where it pins one. just's
        # closing line on a failure is dropped, to show lokf's verdict.
        just=(uvx --from rust-just==1.47.0 just)
        if grep -qx 'name = "rust-just"' uv.lock 2>/dev/null; then just=(uv run --locked just); fi
        if out="$("${just[@]}" lokf-check-refs 2>&1 | grep -v '^error: Recipe ' | tail -1)"; then
          echo "lokf validate --check-refs: $out"
        else
          echo "lokf validate --check-refs: failed, $out"; rc=1
        fi
      else
        echo "lokf validate --check-refs: skipped, uv is not installed; the conventions script runs without its parser's half"
      fi
      # With uv, --strict fails a rule it could not check. Without uv, the
      # shell half runs alone and the line says so.
      if [[ -f scripts/knowledge-conventions.sh ]]; then
        if command -v uv >/dev/null 2>&1; then strict="--strict"; pass="pass"; else strict=""; pass="the shell half passes; the rules that need uv were not checked, since it is not installed"; fi
        if out="$(bash scripts/knowledge-conventions.sh knowledge ${strict:+"$strict"} 2>&1)"; then
          echo "conventions: $pass"
        else
          echo "conventions: failed"; printf '%s\n' "$out" | sed 's/^/    /'; rc=1
        fi
      fi
      exit "$rc"
    ) > "$verdicts" || ok=0
    while IFS= read -r f; do check_lines+=("$f"); echo "   check    $f"; done < "$verdicts"
    rm -f "$verdicts"
    if [[ "$ok" -eq 0 ]]; then
      echo "   FAIL     a check above failed: fix the bundle in the same change, or the host's gate fails on it"
      status=1
    fi
  else
    check_lines+=("skipped (--no-checks)")
    echo "   check    skipped (--no-checks)"
  fi

  # The files to stage, by name: what the sync changed, and what it added.
  if [[ -n "$changed_out" ]]; then printf '%s\n' "${changed[@]}" > "$changed_out"; fi
  # The report as Markdown, for a pull request body or a job summary.
  local body; body="$(mktemp)"
  {
    if [[ -n "$old_pin" && "$old_pin" != "$tag" ]]; then
      echo "Brings the sidecar copies and the skills pin of this repository to Knowledge Trust Ladder [$tag]($link), from $old_pin."
    else
      echo "Brings the sidecar copies and the skills pin of this repository to Knowledge Trust Ladder [$tag]($link)."
    fi
    if [[ ${#copied[@]} -gt 0 ]]; then
      if [[ -n "$old_dir" ]]; then
        echo; echo "The release changed these copies:"; echo
      else
        echo; echo "These copies differed from the templates at $tag, and the release's copy is written over each; ${old_pin:+$old_pin could not be read}${old_pin:-no release was pinned before} to tell a release's change from a local edit:"; echo
      fi
      for f in "${copied[@]}"; do echo "- \`$f\`"; done
    fi
    if [[ ${#overwrote[@]} -gt 0 ]]; then
      local history="git history"
      [[ "$has_git" -eq 1 && "$ignored" -eq 0 ]] || history="the sync's diff"
      echo; echo "A local edit this sync overwrote, since the copy differed from its template at $old_pin. Restore it from $history if it should stay, and propose it to the skills repository:"; echo
      for f in "${overwrote[@]}"; do echo "- \`$f\`"; done
    fi
    if [[ ${#carried[@]} -gt 0 ]]; then
      echo; echo "A setting of this repository's own that the sync wrote over in a workflow. A repository variable keeps it over a sync, where an edit of the file does not:"; echo
      for f in "${carried[@]}"; do
        case "$f" in
          *$'\t'runner$'\t'*) echo "- \`${f%%$'\t'*}\` named a runner of its own, \`${f##*$'\t'}\`. Set the variable \`KNOWLEDGE_RUNNER\` to the runner's label, or to JSON such as \`{\"group\": \"<name>\"}\` for a runner group." ;;
          *) echo "- \`${f%%$'\t'*}\` named a package index of its own. Set the variable \`KNOWLEDGE_UV_INDEX\` to the index's address." ;;
        esac
      done
    fi
    if [[ ${#added[@]} -gt 0 ]]; then
      echo; echo "Added, because a file here needs it:"; echo
      for f in "${added[@]}"; do
        local path="${f%% (*}" why="${f#* (}"; why="${why%)}"
        case "$why" in .*) why="\`${why%% *}\` ${why#* }" ;; esac
        echo "- \`$path\`: $why"
      done
    fi
    if [[ ${#absent[@]} -gt 0 ]]; then
      echo; echo "Not added, for ktl-sidecar's Step 5 to decide:"; echo
      for f in "${absent[@]}"; do echo "- \`$f\`"; done
    fi
    if [[ ${#withheld[@]} -gt 0 ]]; then
      echo; echo "Not added, since \`.lokf/\` is gitignored here and a workflow needs the bundle on a remote branch:"; echo
      for f in "${withheld[@]}"; do echo "- \`$f\`"; done
    fi
    if [[ ${#declined[@]} -gt 0 ]]; then
      echo; echo "Not added, since the \`schema\` line of \`$justfile\` names the bundle's vocabulary and the sync does not add a second one:"; echo
      for f in "${declined[@]}"; do
        if [[ "${f##*|}" == "?" ]]; then
          echo "- \`${f%%|*}\`: the sync cannot read the file that line names"
        else
          echo "- \`${f%%|*}\`: that line names \`${f##*|}\`"
        fi
      done
    fi
    if [[ ${#renamed[@]} -gt 0 ]]; then
      echo; echo "Not added, since the host holds the vocabulary under the name it had before, and the move to the new name is the host's to make:"; echo
      for f in "${renamed[@]}"; do echo "- \`${f%%|*}\`: the host holds it as \`${f##*|}\`"; done
    fi
    if [[ ${#cored[@]} -gt 0 || ${#core_edited[@]} -gt 0 || ${#core_left[@]} -gt 0 ]]; then
      echo; echo "LOKF core, which the domain vocabulary imports, from the lokf release \`$lock\` pins:"; echo
      for f in ${cored[@]+"${cored[@]}"}; do
        IFS='|' read -r dst was want <<< "$f"
        echo "- \`$dst\`: the file of lokf $want, in place of the older one from $was"
      done
      for f in ${core_edited[@]+"${core_edited[@]}"}; do echo "- \`$f\`: the file of lokf $lokf_version, in place of a copy that differed from it, a local edit"; done
      for f in ${core_left[@]+"${core_left[@]}"}; do echo "- \`${f%%: *}\`: left as it is, since ${f#*: }"; done
    fi
    if [[ ${#linked[@]} -gt 0 || ${#link_left[@]} -gt 0 ]]; then
      echo; echo "The link to LOKF's schema for a reader without Python, at the commit tagged with the \`lokf\` floor:"; echo
      for f in ${linked[@]+"${linked[@]}"}; do echo "- \`${f%%|*}\`: the commit tagged v${f##*|}"; done
      for f in ${link_left[@]+"${link_left[@]}"}; do echo "- \`${f%%: *}\`: left as it is, since ${f#*: }"; done
    fi
    if [[ ${#unknown[@]} -gt 0 ]]; then
      echo; echo "Left for the next sync, since this copy of knowledge-sync.sh does not know their rule:"; echo
      for f in "${unknown[@]}"; do echo "- \`${f//\`/}\`"; done
    fi
    if [[ ${#unlisted[@]} -gt 0 ]]; then
      echo; echo "No line of $tag's manifest names these files, so the sync left them as they are. A release may have dropped or renamed the template:"; echo
      for f in "${unlisted[@]}"; do echo "- \`${f//\`/}\`"; done
    fi
    echo
    if [[ "$pin_moved" -eq 1 && "$pin_added" -eq 1 ]]; then
      echo "The skills pin, \`ktl\` in \`$pyproject\`, is added at $tag, since the file pinned no release before, and \`$lock\` holds the package's hashes."
    elif [[ "$pin_moved" -eq 1 ]]; then
      echo "The skills pin, \`ktl\` in \`$pyproject\`, moves from $old_pin to $tag, and \`$lock\` holds the package's hashes.${skill_line:+ $skill_line.}"
    else
      echo "The skills pin: $pin_line."
    fi
    if [[ ${#migrated[@]} -gt 0 ]]; then
      echo; echo "The release also writes these lines into \`$pyproject\`, and the lock is resolved again for them:"; echo
      for f in "${migrated[@]}"; do echo "- \`${f//\`/}\`"; done
    fi
    if [[ ${#left[@]} -gt 0 ]]; then
      echo; echo "Left as they are in \`$pyproject\`, for a person to check against the release's:"; echo
      for f in "${left[@]}"; do echo "- ${f//\`/}"; done
    fi
    echo; echo "The sidecar's checks on the synced copies:"; echo
    for f in ${check_lines[@]+"${check_lines[@]}"}; do echo "- $f"; done
    echo; echo "$changelog_line" | head -1
  } > "$body"
  if [[ -n "$report_out" ]]; then cat "$body" > "$report_out"; fi

  # The diff, for review where git shows none.
  if [[ -n "$diff_out" ]]; then
    if [[ "$dry" -eq 1 ]]; then write_diff "$host" "$diff_out" after; else write_diff "$host" "$diff_out" host; fi
    record_to=""
  fi

  # What git shows of the change, for the commit: every changed file, or
  # beside a gitignored .lokf/ the ones git does not ignore.
  local staged=() subject="chore(sidecar): sync copies and skills pin from $tag"
  for f in "${changed[@]}"; do
    if [[ "$ignored" -eq 0 ]] || ! git -C "$host" check-ignore -q -- "$f" 2>/dev/null; then staged+=("$f"); fi
  done
  if [[ "$dry" -eq 1 ]]; then
    echo ""
    echo "   dry run  nothing was written in $host: the lines above are what a sync to $tag would do"
  elif [[ "$commit" -eq 1 ]]; then
    git -C "$host" add -- "${changed[@]}"
    git -C "$host" commit --quiet -m "$subject"
    echo "   commit   $(git -C "$host" rev-parse --short HEAD) $subject"
  else
    echo ""
    if [[ "$has_git" -eq 0 || "$ignored" -eq 1 ]]; then
      echo "   The files are synced where they are. Read the diff above; the report names what changed."
    fi
    if [[ "$has_git" -eq 1 && ${#staged[@]} -gt 0 ]]; then
      local where="the current branch" whole=() part=""
      [[ "$branch_mode" -eq 0 ]] || where="$branch"
      for f in "${staged[@]}"; do
        if [[ "$readme_edited" -eq 1 && "$f" == "$readme" ]]; then part="$f"; else whole+=("$f"); fi
      done
      if [[ "$ignored" -eq 1 ]]; then
        echo "   The sync also wrote files outside .lokf/, which git shows. Commit them, from $host, on $where:"
      elif [[ -n "$part" ]]; then
        echo "   Then commit, from $host, on $where. $part already held uncommitted edits, so take only the hunk with its link to LOKF's schema when git add -p asks:"
      else
        echo "   Then commit, from $host, on $where:"
      fi
      echo ""
      for i in ${whole[@]+"${!whole[@]}"}; do
        local line="     ${whole[$i]}"; [[ "$i" -eq 0 ]] && line="   git add ${whole[$i]}"
        if [[ "$i" -lt $((${#whole[@]} - 1)) ]]; then echo "$line \\"; else echo "$line"; fi
      done
      [[ -z "$part" ]] || echo "   git add -p $part"
      echo "   git commit -m \"$subject\""
      # git commit takes whatever is staged, so work a person staged before
      # the sync would go into its commit too. The files the commands above
      # stage whole are the sync's; a README staged with a person's edits is
      # not, since git add -p takes the link's hunk alone.
      local prefix others
      prefix="$(git -C "$host" rev-parse --show-prefix 2>/dev/null || true)"
      others="$(git -C "$host" diff --cached --name-only 2>/dev/null | grep -vxF -f <(for f in ${whole[@]+"${whole[@]}"}; do printf '%s\n' "$prefix$f"; done) || true)"
      if [[ -n "$others" ]]; then
        echo "   Files staged before the sync, such as $(sed -n 1p <<< "$others"), would go into the same commit: commit them first, or unstage them with git restore --staged."
      fi
    fi
  fi
  # A pull request needs git to show the sync, so only then is a body kept.
  if [[ "$dry" -eq 1 || "$has_git" -eq 0 || "$ignored" -eq 1 ]]; then
    rm -f "$body"
    return "$status"
  fi
  # The pull request body: the report, then the host's template with the
  # reviewer's checklist, kept under .git/ out of every commit.
  local gitdir body_file
  gitdir="$(git -C "$host" rev-parse --absolute-git-dir 2>/dev/null || printf '%s' "$host/.git")"
  body_file="$gitdir/knowledge-sync-body.md"
  {
    cat "$body"
    if [[ -f "$host/.github/PULL_REQUEST_TEMPLATE/knowledge-sync.md" ]]; then
      echo
      cat "$host/.github/PULL_REQUEST_TEMPLATE/knowledge-sync.md"
    fi
  } > "$body_file" 2>/dev/null || body_file="$body"
  if [[ "$push" -eq 1 ]]; then
    git -C "$host" push --quiet --set-upstream origin "$branch"
    echo "   pushed   origin/$branch"
  fi
  if [[ "$pr" -eq 1 ]]; then
    if ! command -v gh >/dev/null 2>&1; then
      echo "   gh is not installed, so the pull request was not opened; the branch is pushed" >&2
      return 1
    fi
    local url
    url="$(cd "$host" && gh pr create --title "$subject" --body-file "$body_file" --head "$branch" --base "${base#origin/}")"
    echo "   pr       $url"
  elif [[ "$push" -eq 1 ]]; then
    echo ""
    echo "   Then open the pull request, from $host:"
    echo ""
    echo "   gh pr create --title \"$subject\" --body-file \"$body_file\""
  fi
  [[ "$body_file" == "$body" ]] || rm -f "$body"
  return "$status"
}

main "$@"; exit
# Bash reads a script as it runs, so after main a running copy would read on
# into the file the sync wrote over it; the exit stops it. An older copy
# ending in a bare `main "$@"` reads " exit" next from this file, and stops.
