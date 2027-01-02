#!/usr/bin/env bash
# A read-only screen of what this host can and cannot do for the KTL skills.
# Every skill but ktl-docent runs it first and repeats its summary line in
# the hand-off, so a missing tool disables a step before a report offers it.
#
# Each line is `ok`, `warn`, `missing` or `info`, then one summary line:
#   Preflight: <n> missing, <m> warning(s). Missing disables: <steps>.
# It exits 0 whatever it finds: the skills read the lines, and nothing here
# is a gate. It does not start a program of a .lokf/.venv that git tracks.
#
# It needs only Bash 3.2 and POSIX tools, so it runs on the stock bash of
# macOS and in Git for Windows. From PowerShell, run it through that bash,
# as ktl-sidecar/references/portability.md shows.
#
# Usage: knowledge-preflight.sh [repo-root]   (default: the nearest ancestor of
# the current directory holding `.lokf/`, else the current directory)
[ -n "${BASH_VERSION:-}" ] || { echo "run this with bash: bash ${0##*/} [repo-root]" >&2; exit 2; }
set -u

missing=0; warns=0; disables=""
line() { printf '%-8s%-13s%s\n' "$1" "$2" "$3"; }
ok()   { line ok "$1" "$2"; }
info() { line info "$1" "$2"; }
warn() { line warn "$1" "$2"; warns=$((warns + 1)); }
miss() { line missing "$1" "$2"; missing=$((missing + 1)); [ -n "${3:-}" ] && disables="${disables}${disables:+; }$3"; }
have() { command -v "$1" >/dev/null 2>&1; }
# The host of a URL, without its scheme, user, password, port and path. An
# index URL may carry a password, so a URL is only ever printed this way.
hostof() { printf '%s\n' "$1" | sed -e 's#^[A-Za-z][A-Za-z0-9+.-]*://##' -e 's#^[^/@]*@##' -e 's#[/:?].*$##'; }

# ---- root ------------------------------------------------------------------
root="${1:-}"
if [ -z "$root" ]; then
  d="$(pwd -P)"; root="$d"
  while [ "$d" != "/" ]; do
    if [ -d "$d/.lokf" ]; then root="$d"; break; fi
    d="$(dirname "$d")"
  done
fi
root="$(cd "$root" 2>/dev/null && pwd -P)" || { echo "no such directory: ${1:-.}" >&2; exit 2; }

# ---- host ------------------------------------------------------------------
os="$(uname -s 2>/dev/null || echo unknown)"
case "$os" in
  Linux) host=Linux ;;
  Darwin) host=macOS ;;
  MINGW*|MSYS*|CYGWIN*) host="Windows (Git for Windows bash)" ;;
  *) host="$os" ;;
esac
if have sha256sum; then digest="sha256sum"; elif have shasum; then digest="shasum -a 256"; else digest=""; fi
# Only python3 is probed, because bare `python` is Python 2 on some hosts.
# The skills' scripts need 3.11 or later, which an enterprise host's python3
# often is not.
pyv=""
have python3 && pyv="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)"
printf 'Preflight for %s\n' "$root"
ok host "$host, bash ${BASH_VERSION%%(*}; digest: ${digest:-none (macOS: install coreutils, or use uv run python)}; python3: ${pyv:-none (use uv run python)}"
case "$pyv" in
  ""|3.1[1-9]|3.[2-9][0-9]) ;;
  *) warn python "python3 is $pyv and the skills' scripts need 3.11 or later: run each through uv run or the sidecar's .venv, never python3 or python" ;;
esac
# Warn when the skill's copy of this script screens the skill's own folder
# rather than a host: Step 0 runs it from the host repository's root. A copy
# in .lokf/scripts/, and a repository that holds the skill, raise no warning.
self="$(cd "$(dirname "$0")" 2>/dev/null && pwd -P)"
case "$self" in
  */templates/scripts)
    skill="${self%/templates/scripts}"
    if [ -f "$skill/SKILL.md" ]; then
      case "$root/" in
        "$skill"/*) warn root "$root is in the ktl-sidecar skill's own folder, not a repository to screen: run this from the host repository's root, or pass that root" ;;
      esac
    fi ;;
esac

# ---- bundle ----------------------------------------------------------------
# Every find takes a trailing slash. A host may have made .lokf/knowledge a
# link onto a visible knowledge_bundle/ folder, and find never enters a link
# it is handed bare: it would count zero concepts and say nothing.
bundle="$root/.lokf/knowledge"
if [ -d "$bundle" ]; then
  n="$(find "$bundle/" -mindepth 1 -name '.*' -prune -o -name '*.md' -not -name index.md -not -name log.md -not -path "$bundle/diataxis.md" -print | wc -l | tr -d ' ')"
  door="$root/knowledge_bundle"
  if [ -L "$door" ]; then doorway="knowledge_bundle -> $(readlink "$door")"
  elif [ -d "$door" ]; then doorway="knowledge_bundle is a folder or junction"
  else doorway="no knowledge_bundle doorway (ln -s .lokf/knowledge knowledge_bundle, or mklink /J on Windows)"; fi
  ok bundle ".lokf/knowledge, $n concepts; $doorway"
else
  miss bundle "no .lokf/knowledge under $root - run ktl-sidecar first" "every skill but ktl-sidecar"
fi
case "$root" in
  *OneDrive*|*Dropbox*|*iCloud*|*"Google Drive"*|*GoogleDrive*|*Nextcloud*)
    info sync "synced folder: links are per machine, and a conflict copy shows up as a duplicate id (conventions rule 7)" ;;
esac

# ---- git -------------------------------------------------------------------
ingit=0; tracked=""; forge=none
if have git && git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  ingit=1
  if [ -n "$(git -C "$root" ls-files .lokf/knowledge 2>/dev/null | head -n 1)" ]; then tracked="tracked"
  elif git -C "$root" check-ignore -q .lokf 2>/dev/null; then tracked="gitignored (no gate, no pull requests, no scheduled librarian)"
  else tracked="not yet committed"; fi
  shallow="$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null || echo false)"
  crlf="$(git -C "$root" config --get core.autocrlf 2>/dev/null || echo unset)"
  attrs="absent"; [ -f "$root/.lokf/.gitattributes" ] && attrs="present"
  ok git "bundle $tracked; history $([ "$shallow" = true ] && echo shallow || echo full); core.autocrlf=$crlf; .lokf/.gitattributes $attrs"
  [ "$shallow" = true ] && warn git "shallow clone: the conventions script cannot resolve a revision - fetch the full history"
  [ "$attrs" = absent ] && [ -d "$bundle" ] && warn git "no .lokf/.gitattributes: a Windows checkout may differ from CI - ktl-sidecar Step 1 lays it down"
  remote="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
  case "$remote" in
    *github*) forge=github ;;  # github.com, or an Enterprise Server host named after it
    *gitlab*) forge=gitlab ;;
    *codeberg*|*forgejo*|*gitea*) forge=forgejo ;;
    *bitbucket*) forge=bitbucket ;;
    "") forge=none ;;
    *) forge=other ;;
  esac
  gate="$root/.github/workflows/knowledge-registrar.yaml"
  case "$forge" in
    github) if [ -f "$gate" ]; then ok forge "github; gate workflow present"; else warn forge "github; no knowledge-registrar.yaml - ktl-sidecar Step 5 lays it down"; fi ;;
    none) info forge "no origin remote - no gate applies; the host's own review is the record" ;;
    *) info forge "$forge - no gate template for it; the porting recipe is in ktl-sidecar/references/portability.md" ;;
  esac
else
  info git "no git: gate, pull requests and signed-commit checks do not apply; the host's own version history is the record"
fi
if [ -d "$bundle" ]; then
  # Walk the files here: `grep -r --include` is GNU only, and fails in
  # silence on another grep.
  crlf_files=0; bom_files=0; cr="$(printf '\r')"
  while IFS= read -r f; do
    [ "$(head -c 3 "$f" | od -An -tx1 | tr -d ' \n')" = "efbbbf" ] && bom_files=$((bom_files + 1))
    grep -q "$cr" "$f" 2>/dev/null && crlf_files=$((crlf_files + 1))
  done < <(find "$bundle/" -mindepth 1 -name '.*' -prune -o -name '*.md' -print)
  [ "$crlf_files" -gt 0 ] && warn endings "$crlf_files file(s) use CRLF - the conventions script reads them; other tools may not"
  [ "$bom_files" -gt 0 ] && warn endings "$bom_files file(s) start with a byte order mark - conventions rule 9 reports them"
fi

# ---- a revision that history no longer holds --------------------------------
# A rebase, an amend or a squash replaces commits, and a `revision` that
# named one then names nothing: the gate's rule 6 refuses it. Only the
# frontmatter is read, and a shallow clone, which holds no history to ask, is
# left to the conventions script.
if [ -d "$bundle" ] && [ "$ingit" = 1 ] && [ "$(git -C "$root" rev-parse --is-shallow-repository 2>/dev/null)" != true ] && git -C "$root" rev-parse -q --verify HEAD >/dev/null 2>&1; then
  pins="$(find "$bundle/" -mindepth 1 -name '.*' -prune -o -name '*.md' -exec awk '
    FNR == 1 { front = ($0 == "---"); next }
    front && $0 == "---" { front = 0 }
    front && /^[ \t-]*revision:[ \t]*"?[0-9a-f]+"?[ \t]*$/ {
      v = $0; sub(/^[ \t-]*revision:[ \t]*"?/, "", v); sub(/"?[ \t]*$/, "", v)
      if (length(v) >= 7 && length(v) <= 40) print v
    }' {} + 2>/dev/null | sort -u)"
  if [ -n "$pins" ]; then
    # One read of the history and one of the objects, however many pins.
    lost="$( { git -C "$root" rev-list HEAD 2>/dev/null | sed 's/^/H /'
               printf '%s\n' "$pins" | sed 's/$/^{commit}/' | git -C "$root" cat-file --batch-check 2>/dev/null | sed 's/^/C /'
             } | awk '$1 == "H" { held[$2] = 1; next } { n++; if ($3 != "commit" || !($2 in held)) print n }')"
    if [ -n "$lost" ]; then
      names="$(printf '%s\n' "$pins" | awk -v lost="$lost" 'BEGIN { split(lost, at, "\n"); for (i in at) want[at[i]] = 1 } NR in want { if (++shown <= 3) out = out (out == "" ? "" : ", ") substr($0, 1, 10) } END { print out }')"
      count="$(printf '%s\n' "$lost" | wc -l | tr -d ' ')"
      warn revisions "$count revision value(s) name a commit that is not in the history of HEAD ($names$([ "$count" -gt 3 ] && printf ', ...')), as after a rebase, an amend or a squash - the gate refuses each; knowledge-conventions.sh names the concepts, and ktl-librarian repins them (references/gate.md in ktl-sidecar)"
    fi
  fi
fi

# ---- the rules of this repository for a commit ------------------------------
# Its AI covenant, its contributing guide and its instructions to agents say
# how a commit is made here and whether one may name an AI. A session reads
# them before its first commit, since its own tool may add a line to each.
rules=""; trailers=""
for f in AI_COVENANT.md CONTRIBUTING.md .github/CONTRIBUTING.md docs/CONTRIBUTING.md AGENTS.md CLAUDE.md GEMINI.md .github/copilot-instructions.md; do
  [ -f "$root/$f" ] || continue
  rules="${rules}${rules:+, }$f"
  if grep -qiE 'co-authored-by|generated with' "$root/$f" 2>/dev/null; then trailers="${trailers}${trailers:+, }$f"; fi
done
if [ -n "$rules" ]; then
  info rules "$rules: the rules of this repository for a commit - read them before the first commit${trailers:+; a co-author trailer or a line a tool adds is spoken of in $trailers}. Where they and what your session adds to a commit disagree, make no commit: stop, and ask the person to commit"
fi

# ---- identity and signing --------------------------------------------------
id=""
if have gh; then
  if gh auth status >/dev/null 2>&1; then
    id="$(gh api user --jq .login 2>/dev/null || true)"
    [ -n "$id" ] && ok identity "gh logged in: confirmations record as human:$id"
    [ -z "$id" ] && warn identity "gh logged in but the login could not be read - a CI token has no user; otherwise offline"
  else
    warn identity "gh installed but not logged in - gh auth login"
  fi
elif have glab; then
  if glab auth status >/dev/null 2>&1; then
    id="$(glab api user 2>/dev/null | sed -n 's/.*"username":"\([^"]*\)".*/\1/p' | head -n 1)"
    [ -n "$id" ] && ok identity "glab logged in: confirmations record as human:$id"
  else
    warn identity "glab installed but not logged in - glab auth login"
  fi
fi
if [ -z "$id" ]; then
  case "$forge" in
    github) miss identity "no authenticated login (gh) - the signing-key route in ktl-curator/references/portability.md is the alternative" "Confirm, Correct now (ktl-curator), named feedback (ktl-docent)" ;;
    gitlab|forgejo|bitbucket|other) miss identity "no authenticated login (glab, or the signing-key route in ktl-curator/references/portability.md)" "Confirm, Correct now (ktl-curator), named feedback (ktl-docent)" ;;
    none) info identity "no forge: on a synced folder the id is the account the platform's version history shows (ktl-curator/references/portability.md)" ;;
  esac
fi
key=""; fmt=openpgp
if [ "$ingit" -eq 1 ]; then
  # --bool reads yes/on/1 as git does; no user.signingkey means git picks the
  # key by the committer's email, which is signing, not its absence.
  sign="$(git -C "$root" config --bool --get commit.gpgsign 2>/dev/null || echo false)"
  fmt="$(git -C "$root" config --get gpg.format 2>/dev/null || echo openpgp)"
  key="$(git -C "$root" config --get user.signingkey 2>/dev/null || true)"
  # An SSH key may be named by a path that starts with ~, which git expands
  # and a shell reading the value does not.
  if [ "$fmt" = ssh ] && [ -n "$key" ]; then key="$(git -C "$root" config --type=path --get user.signingkey 2>/dev/null || printf '%s' "$key")"; fi
  headsig="unsigned"; git -C "$root" cat-file commit HEAD 2>/dev/null | grep -qE '^gpgsig' && headsig="signed"
  if [ "$sign" = true ]; then
    if [ -n "$key" ]; then keyshow="${key##*/}"; else keyshow="by committer email"; fi
    ok signing "commit.gpgsign on ($fmt key $keyshow); HEAD $headsig"
    if [ "$fmt" = ssh ]; then have ssh-keygen || warn signing "gpg.format is ssh but ssh-keygen is not installed - commits will fail to sign"
    else have gpg || warn signing "gpg.format is $fmt but gpg is not installed - commits will fail to sign"; fi
  else
    warn signing "commit signing off - a curation pull request you open yourself fails the gate (docs/signing-commits.md in knowledge-trust-ladder)"
  fi
fi

# ---- the forge-free gate: keys on file under .lokf/curators/ ---------------
if [ -d "$root/.lokf/curators" ]; then
  nk="$(find "$root/.lokf/curators/" \( -name '*.asc' -o -name '*.pub' \) | wc -l | tr -d ' ')"
  mine="your signing key is not checked (none configured)"
  if [ -n "$key" ]; then
    onfile=0
    if [ "$fmt" = ssh ]; then
      # user.signingkey is a public key file, the private key beside one, or the key itself
      case "$key" in ssh-*|ecdsa-*|sk-*) pub="$key" ;; key::*) pub="${key#key::}" ;; *.pub) pub="$(cat "$key" 2>/dev/null)" ;; *) pub="$(cat "$key.pub" 2>/dev/null)" ;; esac
      blob="$(printf '%s\n' "$pub" | awk 'NR==1 {print $2}')"
      [ -n "$blob" ] && grep -qsF -- "$blob" "$root/.lokf/curators"/*.pub && onfile=1
    elif have gpg; then
      for fp in $(gpg --batch --with-colons --list-keys "$key" 2>/dev/null | awk -F: '$1=="fpr" {print $10}'); do
        for k in "$root/.lokf/curators"/*.asc; do
          [ -f "$k" ] && gpg --batch --quiet --with-colons --import-options show-only --import "$k" 2>/dev/null | grep -q ":$fp:" && onfile=1
        done
      done
    fi
    if [ "$onfile" -eq 1 ]; then mine="yours is on file"; else mine="yours is not on file - confirmations you sign will fail it until a maintainer adds it in its own change"; fi
  fi
  if [ "${nk:-0}" -eq 0 ]; then warn curators ".lokf/curators/ exists but holds no .asc or .pub key - the forge-free gate fails every confirmation"
  elif [ "$mine" = "yours is on file" ]; then ok curators "$nk key(s) on file; $mine"
  else warn curators "$nk key(s) on file; $mine"; fi
  if ! have gpg && ls "$root/.lokf/curators"/*.asc >/dev/null 2>&1; then warn curators "GPG keys on file but gpg is not installed - knowledge-provenance.sh cannot verify them here"; fi
  if ! have ssh-keygen && ls "$root/.lokf/curators"/*.pub >/dev/null 2>&1; then warn curators "SSH keys on file but ssh-keygen is not installed - knowledge-provenance.sh cannot verify them here"; fi
else
  info curators "no .lokf/curators/ - the forge-free gate skips; only the forge's own gate, if any, checks a confirmation"
fi

# ---- toolkit ---------------------------------------------------------------
# The index uv installs from: UV_DEFAULT_INDEX (a URL, or name=URL), the
# older UV_INDEX_URL, else the default index of a user or system uv.toml,
# else PyPI. The lock and network lines name its host.
index="${UV_DEFAULT_INDEX:-${UV_INDEX_URL:-}}"
case "$index" in *=http*) index="${index#*=}" ;; esac
if [ -z "$index" ]; then
  for f in "${XDG_CONFIG_HOME:-${HOME:-}/.config}/uv/uv.toml" /etc/uv/uv.toml; do
    [ -f "$f" ] || continue
    # An [[index]] table with `default = true` names the default index; a
    # top-level index-url is the older spelling of the same.
    index="$(awk '
      function flush() { if (inidx && dflt && url != "") found = url }
      /^[[:space:]]*\[\[index\]\]/ { flush(); inidx = 1; url = ""; dflt = 0; next }
      /^[[:space:]]*\[/ { flush(); inidx = 0; next }
      inidx && /^[[:space:]]*url[[:space:]]*=/ { url = $0; sub(/^[^"]*"/, "", url); sub(/".*$/, "", url) }
      inidx && /^[[:space:]]*default[[:space:]]*=[[:space:]]*true/ { dflt = 1 }
      !inidx && /^[[:space:]]*index-url[[:space:]]*=/ { top = $0; sub(/^[^"]*"/, "", top); sub(/".*$/, "", top) }
      END { flush(); if (found != "") print found; else if (top != "") print top }' "$f")"
    [ -n "$index" ] && break
  done
fi
index="${index:-https://pypi.org/simple}"
ihost="$(hostof "$index")"
# The lokf floor a pyproject.toml names, with extras or without: <file>.
lokf_floor_in() { sed -n 's/.*"lokf\(\[[a-z, ]*\]\)\{0,1\}>=\([0-9.]*\)".*/\2/p' "$1" 2>/dev/null | head -n 1; }
floor="$(lokf_floor_in "$root/.lokf/pyproject.toml")"
# `uv sync` writes .lokf/.venv and git ignores it, so one that git tracks
# came with a commit, and the preflight does not start a program of it. The
# report asks git the same two questions. The second follows a link, and
# reads a .lokf/ that is a repository of its own.
venv_tracked=0
if [ "$ingit" = 1 ] && { [ -n "$(git -C "$root" ls-files -- ':(icase).lokf/.venv' 2>/dev/null | sed -n 1p)" ] ||
     [ -n "$(unset GIT_DIR GIT_WORK_TREE; git -C "$root/.lokf/.venv" ls-files 2>/dev/null | sed -n 1p)" ]; }; then
  venv_tracked=1
  miss toolkit "git tracks .lokf/.venv, and a toolkit that a commit brings is not run - take that folder out of git, then run uv sync in .lokf/" "every step that looks in .lokf/.venv for its program: lokf, the pen, the conventions check and the ingest"
fi
if have uv; then
  if [ "$venv_tracked" = 1 ]; then
    info toolkit "uv $(uv --version 2>/dev/null | sed 's/^uv //'); lokf was not asked its version (floor >=${floor:-?})"
  elif [ -d "$root/.lokf/.venv" ]; then
    installed="$(cd "$root/.lokf" && uv run --no-sync lokf --version 2>/dev/null | sed -n 's/^lokf //p')"
    ok toolkit "uv $(uv --version 2>/dev/null | sed 's/^uv //'); lokf ${installed:-unknown} installed (floor >=${floor:-?})"
  elif [ -f "$root/.lokf/pyproject.toml" ]; then
    warn toolkit "uv present, toolkit not installed - run just lokf-install (or uv sync) in .lokf/ (floor >=${floor:-?})"
  else
    info toolkit "uv $(uv --version 2>/dev/null | sed 's/^uv //') present; no .lokf/pyproject.toml yet"
  fi
  # The gate's recipe checks LOKF's SHACL shapes only where uv.lock holds
  # lokf's shacl extra.
  if [ -f "$root/.lokf/uv.lock" ] && ! grep -qx 'name = "pyshacl"' "$root/.lokf/uv.lock"; then
    warn toolkit "uv.lock holds no pyshacl, so just lokf-check-refs skips LOKF's SHACL shapes - write \"lokf[build,shacl]\" in .lokf/pyproject.toml and run uv lock there"
  fi
  # A domain vocabulary imports the copy of LOKF core beside it, and the gate
  # runs the lokf that uv.lock pins. A copy from another release can reject a
  # concept that lokf reads. A copy sits in .lokf/schema/, or at the root of
  # .lokf/ for an older sidecar or linkml-sidecar.
  pinned="$(awk '/^name = "lokf"$/ { hit = 1; next } hit { if (sub(/^version = "/, "")) { sub(/".*$/, ""); print } exit }' "$root/.lokf/uv.lock" 2>/dev/null)"
  pinned="${pinned:-${installed:-}}"
  for core in .lokf/schema/lokf.yaml .lokf/lokf.yaml; do
    copy="$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' "$root/$core" 2>/dev/null | head -n 1)"
    if [ -n "$copy" ] && [ -n "$pinned" ] && [ "$copy" != "$pinned" ]; then
      warn core "$core is lokf $copy's schema and the toolkit is lokf $pinned - the next sync writes the pinned release's lokf.yaml over it, or copy the installed package's by hand, as step 1 of ktl-librarian's domain-vocabulary.md shows"
    fi
  done
  if have just; then ok just "just $(just --version 2>/dev/null | sed 's/^just //')"; else info just "just not installed - uvx --from rust-just just works the same"; fi
  # The workflows run the just uv.lock pins, checked by hash, where it pins one.
  if [ -f "$root/.lokf/uv.lock" ] && ! grep -qx 'name = "rust-just"' "$root/.lokf/uv.lock"; then
    info just-pin "uv.lock pins no just, so the workflows fetch rust-just by version; uv add rust-just==1.47.0 in .lokf/ pins it by hash"
  fi
else
  miss toolkit "uv not installed - lokf validate, convert and query unavailable, and the conventions script skips its parser's half (rules 2, 3, 4, 7, 9, 10, 12, 13, 14, 15, 16, 17, 18); only the manual schema cross-check remains" "lokf validate and thirteen of the eighteen conventions (every skill's audit)"
fi

# A lokf command given no --schema reads `[tool.lokf] schema` in
# pyproject.toml. The recipes pass the justfile's `schema :=` line when it is
# set, and the release, the website and the librarian read only that line, so
# the two must name one file.
jschema="$(sed -n 's/^schema := "\([^"]*\)"$/\1/p' "$root/.lokf/justfile" 2>/dev/null | head -n 1)"
tschema="$(awk -v q="'" '
  /^[[:space:]]*\[/ { intool = ($0 ~ /^[[:space:]]*\[tool\.lokf\][[:space:]]*(#.*)?$/); next }
  intool && /^[[:space:]]*schema[[:space:]]*=/ {
    v = $0; sub(/^[^=]*=[[:space:]]*/, "", v)
    if (match(v, /^"[^"]*"/) || match(v, "^" q "[^" q "]*" q)) print substr(v, 2, RLENGTH - 2)
    exit
  }' "$root/.lokf/pyproject.toml" 2>/dev/null)"
jschema="${jschema#./}"
tschema="${tschema#./}"
if [ -n "$tschema" ] && [ -z "$jschema" ]; then
  warn schema "[tool.lokf] schema in .lokf/pyproject.toml is $tschema and the justfile's schema line is empty - the recipes check against it, the release and the librarian do not; put the same path on the line"
elif [ -n "$tschema" ] && [ "$tschema" != "$jschema" ]; then
  warn schema "[tool.lokf] schema in .lokf/pyproject.toml is $tschema and the justfile's schema line is $jschema - the recipes check against the line, a bare lokf command against pyproject.toml; set both to one path"
fi
# Schema files belong in .lokf/schema/: the domain vocabulary, the copy of
# LOKF core and each file the schema imports. An older sidecar keeps them at
# the root of .lokf/. A root file with a namesake in schema/ is a stale copy,
# since the sync updates only the one in schema/. A schema outside .lokf/, as
# an older linkml-sidecar names, imports the root lokf.yaml by its path, so
# that file is not reported.
loose="" twice=""
for f in "$root"/.lokf/*.yaml "$root"/.lokf/*.yml; do
  if [ ! -f "$f" ] || ! grep -q '^id:' "$f" || ! grep -qE '^(imports|classes|slots|prefixes):' "$f"; then continue; fi
  case "$jschema:${f##*/}" in ../*:lokf.yaml) continue ;; esac
  if [ -f "$root/.lokf/schema/${f##*/}" ]; then twice="$twice${twice:+ }${f##*/}"; else loose="$loose${loose:+ }${f##*/}"; fi
done
if [ -n "$twice" ]; then
  warn schema "both .lokf/ and .lokf/schema/ hold $twice - keep the copy in schema/, git rm the other, and point the schema line and [tool.lokf] schema into schema/"
fi
if [ -n "$loose" ]; then
  info schema "schema files at the root of .lokf/: $loose - git mv them into .lokf/schema/ and point the schema line and [tool.lokf] schema into schema/"
fi
# domain.yaml is the name the domain catalogue vocabulary had before. A domain
# host that still names it, or holds it and names no catalogue.yaml, keeps
# its build, and the sync adds no second vocabulary beside it, so the move to
# catalogue.yaml is the host's to make.
if [ -f "$root/.github/workflows/knowledge-federation.yaml" ]; then
  if [ "${jschema##*/}" = domain.yaml ]; then
    info schema "the justfile's schema line names $jschema, the name catalogue.yaml had before - a sync adds no second vocabulary beside it; move to catalogue.yaml by hand, as ktl-librarian's references/domain-vocabulary.md says"
  elif [ ! -f "$root/.lokf/schema/catalogue.yaml" ]; then
    for f in schema/domain.yaml domain.yaml; do
      [ -f "$root/.lokf/$f" ] || continue
      info schema ".lokf/$f is catalogue.yaml under the name it had before - a sync adds no second vocabulary beside it; move to catalogue.yaml by hand, as ktl-librarian's references/domain-vocabulary.md says"
      break
    done
  fi
fi
# The gate, the release and the scheduled librarian install the toolkit with
# `uv sync --locked`, which fails when git holds no lock to install from.
if [ "$ingit" = 1 ] && [ "$tracked" = tracked ] && [ -f "$root/.lokf/pyproject.toml" ] && [ -f "$root/.github/workflows/knowledge-registrar.yaml" ] \
   && [ -z "$(git -C "$root" ls-files .lokf/uv.lock 2>/dev/null | head -n 1)" ]; then
  warn toolkit ".lokf/uv.lock is not in git - the gate installs the toolkit with uv sync --locked and fails without it; run uv lock in .lokf/ and commit the file"
fi
# A lock records the index it was made against, and every file's address
# there. Where uv reads another index, uv sync --locked fails on it, and
# uv sync rewrites every address to the index uv reads.
if [ -f "$root/.lokf/uv.lock" ]; then
  lhost="$(hostof "$(sed -n 's/.*registry = "\([^"]*\)".*/\1/p' "$root/.lokf/uv.lock" | sort | uniq -c | sort -rn | head -n 1 | sed 's/^ *[0-9]* *//')")"
  if [ -n "$lhost" ] && [ "$lhost" != "$ihost" ]; then
    warn lock ".lokf/uv.lock was made against $lhost, and uv here reads $ihost - uv sync in .lokf/ rewrites it to $ihost; commit that only where the gate's runner reads $ihost too"
  fi
fi

# ---- installed skills, and drift between copies -----------------------------
# gh skill install rewrites a SKILL.md as it installs it: the frontmatter keys
# come out sorted, a quoted value can come out plain, a metadata block names
# the source, and the blank line after the frontmatter goes. These print the
# frontmatter with each value unquoted, sorted and without that block, and
# the body without its leading blank lines, so two copies of one release
# compare the same however each was installed.
skill_md_head() {
  awk -v q="'" '
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    /^metadata:/ { block = 1; next }
    block && /^[ \t]/ { next }
    { block = 0 }
    /^[ \t]/ { print; next }
    {
      key = $0; sub(/:.*/, "", key)
      value = $0; sub(/^[^:]*:[ \t]*/, "", value); sub(/[ \t]+$/, "", value)
      n = length(value)
      if (n >= 2 && substr(value, 1, 1) == q && substr(value, n, 1) == q) { value = substr(value, 2, n - 2); gsub(q q, q, value) }
      else if (n >= 2 && substr(value, 1, 1) == "\"" && substr(value, n, 1) == "\"") value = substr(value, 2, n - 2)
      print key ": " value
    }' "$1" | LC_ALL=C sort
}
skill_md_body() {
  awk 'NR == 1 && $0 == "---" { head = 1; next }
       head { if ($0 == "---") { head = 0; lead = 1 }; next }
       lead && $0 == "" { next }
       { lead = 0; print }' "$1"
}
# Two copies of a skill hold one release when every file matches, the
# SKILL.md compared through skill_md_head and skill_md_body. The .ktl-release
# file that ktl skills install leaves in a copy is passed over.
same_skill() {
  local differ
  differ="$(diff -rq "$1" "$2" 2>&1 | grep -vF .ktl-release)"
  [ -z "$differ" ] && return 0
  [ "$differ" = "Files $1/SKILL.md and $2/SKILL.md differ" ] || return 1
  cmp -s <(skill_md_head "$1/SKILL.md") <(skill_md_head "$2/SKILL.md") && cmp -s <(skill_md_body "$1/SKILL.md") <(skill_md_body "$2/SKILL.md")
}
found=""; templates=""
for dir in .claude/skills .github/skills .agents/skills skills; do
  here=""
  for s in ktl-sidecar ktl-librarian ktl-curator ktl-docent ktl-prose ktl-website; do
    [ -f "$root/$dir/$s/SKILL.md" ] && here="$here ${s#ktl-}"
  done
  [ -n "$here" ] && found="${found}${found:+; }$dir:$here"
done
# The templates to compare host copies against: bare skills/ first (the
# repository that publishes the skills), then the ktl package that
# .lokf/pyproject.toml pins, in .lokf/.venv, then the wrapper's install
# locations in its order.
for dir in "$root/skills" "$root"/.lokf/.venv/lib/python3*/site-packages/ktl/skills "$root/.lokf/.venv/Lib/site-packages/ktl/skills" \
           "$root/.claude/skills" "$root/.github/skills" "$root/.agents/skills"; do
  [ -z "$templates" ] && [ -d "$dir/ktl-sidecar/templates" ] && templates="$dir/ktl-sidecar/templates"
done
if [ -n "$found" ]; then
  ok skills "$found"
  for s in ktl-sidecar ktl-librarian ktl-curator ktl-docent ktl-prose ktl-website; do
    first=""
    for dir in .claude/skills .github/skills .agents/skills skills; do
      [ -d "$root/$dir/$s" ] || continue
      if [ -z "$first" ]; then first="$root/$dir/$s"
      elif [ "$(cd "$first" && pwd -P)" != "$(cd "$root/$dir/$s" && pwd -P)" ] && ! same_skill "$first" "$root/$dir/$s"; then
        warn skills "two copies of $s differ: ${first#"$root"/} and $dir/$s - one is stale; ktl skills update replaces it, or remove it"
      fi
    done
  done
else
  info skills "no KTL skill installed under .claude/skills, .github/skills, .agents/skills or skills/"
fi
# Skills installed for one user serve that user's live sessions. The
# scheduled librarian runs on a fresh runner and reads only a copy in the
# repository.
user=""
for dir in .claude/skills .copilot/skills .agents/skills; do
  here=""
  for s in ktl-sidecar ktl-librarian ktl-curator ktl-docent ktl-prose ktl-website; do
    [ -f "${HOME:-/nonexistent}/$dir/$s/SKILL.md" ] && here="$here ${s#ktl-}"
  done
  [ -n "$here" ] && user="${user}${user:+; }~/$dir:$here"
done
[ -z "$user" ] || info skills "user scope: $user; the scheduled librarian needs a copy in the repository"

# ---- host copies of the sidecar's templates ----------------------------------
# A missing script is a gap rather than drift, and is reported whether or not
# a sidecar is installed to compare against. The conventions script runs its
# Python half, so a .sh without the .py is a gate that fails. An earlier
# ktl-docent runs the host's knowledge-feedback.sh, and without it edits
# feedback.md by hand, which that script exists to stop.
script_gaps=""
if [ -f "$root/.lokf/scripts/knowledge-conventions.sh" ] && [ ! -f "$root/.lokf/scripts/knowledge-conventions.py" ]; then
  script_gaps=".lokf/scripts/knowledge-conventions.py missing beside the .sh, which runs it"
fi
if [ -d "$bundle" ] && [ ! -f "$root/.lokf/scripts/knowledge-feedback.sh" ]; then
  script_gaps="${script_gaps}${script_gaps:+, }.lokf/scripts/knowledge-feedback.sh missing, so an earlier ktl-docent must edit feedback.md by hand"
fi
if [ -d "$bundle" ] && [ ! -f "$root/.lokf/scripts/knowledge-apply.sh" ]; then
  script_gaps="${script_gaps}${script_gaps:+, }.lokf/scripts/knowledge-apply.sh missing, so ktl-librarian must write the bundle by hand"
fi
if [ -d "$bundle" ] && [ ! -f "$root/.lokf/scripts/knowledge-report.sh" ]; then
  script_gaps="${script_gaps}${script_gaps:+, }.lokf/scripts/knowledge-report.sh missing, so ktl-curator and an earlier ktl-docent must work each trust label out by hand"
fi
# The copies compared are the `copy` and `chosen` lines of the templates'
# own knowledge-sync.manifest, which knowledge-sync.sh holds at the
# release's bytes.
if [ -n "$templates" ] && [ -d "$root/.lokf" ] && [ ! -f "$templates/knowledge-sync.manifest" ]; then
  warn copies "${templates#"$root"/} has no knowledge-sync.manifest, so the installed sidecar predates it and the host's copies were not compared; reinstall the sidecar at the release .lokf/pyproject.toml pins"
elif [ -n "$templates" ] && [ -d "$root/.lokf" ]; then
  drift="$script_gaps"
  while read -r rule template copy _; do
    case "$rule" in copy|chosen) ;; *) continue ;; esac
    src="$templates/$template"; dst="$root/$copy"
    [ -f "$dst" ] || continue
    [ -f "$src" ] || { drift="${drift}${drift:+, }$copy (the installed sidecar lists it and lacks it)"; continue; }
    cmp -s "$src" "$dst" || drift="${drift}${drift:+, }$copy"
  done < <(sed 's/#.*//' "$templates/knowledge-sync.manifest")
  if [ -z "$drift" ]; then
    ok copies "host copies match the installed sidecar's templates (${templates#"$root"/})"
  else
    warn copies "differ from ${templates#"$root"/}: $drift - a deliberate host edit, or a template bump not yet copied (ktl-sidecar repair)"
  fi
elif [ -n "$script_gaps" ]; then
  warn copies "$script_gaps - the ktl-sidecar repair lays it down"
fi
# The README links LOKF's schema, for a reader without Python, at the commit
# tagged with the lokf floor. Where the installed sidecar sets the same
# floor, its template's link gives that commit. Under another floor, only
# the version the link names is read.
schema_link='(raw\.githubusercontent\.com/nicholsn/lokf|github\.com/nicholsn/lokf/blob)/([^/[:space:]<>()]+)/lokf\.yaml'
rlink="$(grep -E "$schema_link" "$root/.lokf/README.md" 2>/dev/null | head -n 1)"
if [ -n "$rlink" ] && [[ "$floor" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  [[ "$rlink" =~ $schema_link ]]; rref="${BASH_REMATCH[2]}"; tref=""
  if [ -n "$templates" ] && [ "$(lokf_floor_in "$templates/pyproject.toml")" = "$floor" ] \
     && [[ "$(grep -E "$schema_link" "$templates/README.md" 2>/dev/null | head -n 1)" =~ $schema_link ]]; then
    tref="${BASH_REMATCH[2]}"
  fi
  vre="v${floor//./[.]}([^0-9]|\$)"; why=""
  if [ -n "$tref" ]; then
    [ "$rref" = "$tref" ] || why="at ${rref:0:12}, where the installed sidecar's template links ${tref:0:12}"
  elif ! [[ "$rref" =~ ^[0-9a-f]{40}$ ]]; then
    why="at $rref, a tag or branch rather than a commit"
  elif ! [[ "$rlink" =~ $vre ]]; then
    why="on a line that does not name v$floor"
  fi
  [ -z "$why" ] || warn readme ".lokf/README.md links LOKF's schema $why - move the link to the commit tagged v$floor, the lokf floor, as ktl-librarian's references/audit.md shows; a sync to a release with that floor moves a list item of its own"
fi

# ---- scripts ---------------------------------------------------------------
# The pen and the conventions script each run a Python half: on the
# sidecar's .venv when it holds pyyaml on Python 3.11 or later, else through
# uv after uv_ready, a copy of their function. Installing both here, into
# uv's cache and never the repository, shows whether uv can install from the
# host's index. uv keeps one environment per script, so each is installed.
# Only the pen falls back to python3.
uvflags=(); uverr=""; uvhint="Run uv sync in .lokf/ to pin them by hash."
uv_ready() {
  local err names name again unpinned lifted=""
  command -v uv >/dev/null 2>&1 || return 1
  uv sync --offline --quiet --script "$1" >/dev/null 2>&1 && return 0
  until err="$(uv sync --color never --script "$1" ${uvflags[@]+"${uvflags[@]}"} 2>&1 >/dev/null)"; do
    names="$(printf '%s\n' "$err" | sed -n 's/^warning: \([^ ]*\) is missing an upload date.*/\1/p' | tr -d '\140' | sed 's/-[0-9].*//' | tr '[:upper:]' '[:lower:]' | tr '_.' '--' | sort -u)"
    again=""; unpinned=""
    for name in $names; do
      case " $lifted " in *" $name "*) again=1 ;; esac
      case "$name" in *[!a-z0-9-]*) unpinned="$unpinned $name"; continue ;; esac
      grep -qiE "^# dependencies = .*\"${name//-/[-_.]}==" "$1" || unpinned="$unpinned $name"
    done
    if [ -z "$names" ] || [ -n "$again$unpinned" ]; then
      uverr="$(printf '%s\n' "$err" | grep -v ' is missing an upload date' || true)"
      [ -z "$unpinned" ] || uverr+=$'\n'"${0##*/}: the package index serves no upload times for$unpinned, which the script's header does not pin with ==, so exclude-newer stays."
      return 1
    fi
    for name in $names; do uvflags+=(--exclude-newer-package "$name=false"); lifted="$lifted $name"; done
  done
  [ -z "$lifted" ] || echo "${0##*/}: the package index serves no upload times, so exclude-newer is lifted for$lifted. The versions stay pinned. $uvhint" >&2
  return 0
}
if [ -d "$bundle" ] && [ -f "$root/.lokf/scripts/knowledge-apply.py" ] && [ -f "$root/.lokf/scripts/knowledge-conventions.py" ]; then
  venv="$root/.lokf/.venv/bin/python"; [ -e "$venv" ] || venv="$root/.lokf/.venv/Scripts/python.exe"
  if [ "$venv_tracked" = 1 ]; then
    info scripts "not probed, since git tracks .lokf/.venv, where the pen and the conventions script look first for their Python"
  elif [ -x "$venv" ] && "$venv" -c 'import sys; assert sys.version_info >= (3, 11); import yaml' >/dev/null 2>&1; then
    ok scripts "the pen and the conventions script run on .lokf/.venv"
  elif have uv; then
    unready=""; lost=""; pen=""
    for s in apply conventions; do
      uv_ready "$root/.lokf/scripts/knowledge-$s.py" 2>/dev/null && continue
      if [ "$s" = apply ] && have python3 && python3 -c 'import sys; assert sys.version_info >= (3, 11); import yaml' >/dev/null 2>&1; then
        pen="; the pen runs on python3's own pyyaml"; continue
      fi
      unready="${unready}${unready:+ and }knowledge-$s.py"
      case "$s" in
        apply) lost="the pen (ktl-librarian writes nothing)" ;;
        *) lost="${lost}${lost:+ and }the conventions check (the gate fails)" ;;
      esac
    done
    if [ -z "$unready" ]; then
      ok scripts "uv installs the scripts' packages${uvflags[0]+; the index serves no upload times, so exclude-newer is lifted for the pinned ones}$pen"
    else
      # uv prints an informational line before its error, so the error line
      # is named, or else the last line, which is the script's own reason.
      why="$(printf '%s\n' "$uverr" | grep -E '^(error:|x |× )' | head -n 1)"
      [ -n "$why" ] || why="$(printf '%s\n' "$uverr" | grep -v '^[[:space:]]*$' | tail -n 1)"
      miss scripts "uv could not install the packages of $unready${why:+ ($why)}$pen - run uv sync in .lokf/, and both scripts use that .venv" "$lost"
    fi
  elif ! { have python3 && python3 -c 'import sys; assert sys.version_info >= (3, 11); import yaml' >/dev/null 2>&1; }; then
    miss scripts "no .lokf/.venv, no uv, and no python3 3.11 or later with pyyaml - the pen cannot start; install uv, or run uv sync in .lokf/" "the pen (ktl-librarian writes nothing)"
  fi
fi

# ---- ingest ----------------------------------------------------------------
# A host that mirrors sources from outside the repository has .lokf/ingest.yaml.
# The status line of knowledge-ingest.sh counts entries and mirrored files and
# names the tokens present, never a value. That line is a warning when the
# disk has lost a mirror file the lock names, or the mirror holds a file the
# lock does not name. So is a git too old for a `git` entry, which the run
# refuses.
if [ -f "$root/.lokf/ingest.yaml" ]; then
  if [ -f "$root/.lokf/scripts/knowledge-ingest.sh" ] && [ "$venv_tracked" = 1 ]; then
    info ingest ".lokf/ingest.yaml is here; its status was not read, since git tracks .lokf/.venv, where knowledge-ingest.sh looks first for its Python"
  elif [ -f "$root/.lokf/scripts/knowledge-ingest.sh" ]; then
    status="$(bash "$root/.lokf/scripts/knowledge-ingest.sh" --root "$root" --status 2>/dev/null)" || status=""
    case "$status" in
      "ingest: "*"missing from the mirror"*|"ingest: "*"the lock does not name"*|"ingest: "*"this git is "*) warn ingest "${status#ingest: }" ;;
      "ingest: "*) info ingest "${status#ingest: }" ;;
      *) info ingest ".lokf/ingest.yaml is here; its status was not read (no .lokf/.venv or python3 3.11 or later with pyyaml, and uv could not run it)" ;;
    esac
  else
    warn ingest ".lokf/ingest.yaml is here but .lokf/scripts/knowledge-ingest.sh is not, so nothing is mirrored - the ktl-sidecar repair lays it down"
  fi
fi

# ---- session ---------------------------------------------------------------
unattended=""
for v in CI GITHUB_ACTIONS GITLAB_CI TF_BUILD; do
  val="${!v:-}"; [ -n "$val" ] && unattended="${unattended}${unattended:+, }$v"
done
agent=""
[ -n "${CLAUDECODE:-}" ] && agent="Claude Code"
[ -n "${CODESPACES:-}" ] && agent="${agent}${agent:+, }Codespaces"
[ "${TERM_PROGRAM:-}" = vscode ] && agent="${agent}${agent:+, }VS Code terminal"
if [ -n "$unattended" ]; then
  info session "unattended ($unattended set): ktl-curator stops after its report; ktl-librarian writes the bundle only through knowledge-apply.sh"
else
  info session "attended${agent:+ ($agent)}: a person can answer item by item"
fi
if have curl; then
  if curl -sI --max-time 4 "${index%/}/lokf/" >/dev/null 2>&1; then info network "$ihost reachable"; else warn network "$ihost unreachable - uv cannot install the toolkit here, and version checks fail"; fi
else
  warn network "curl not installed - the signing-key identity route and the version check need it"
fi

printf 'Preflight: %d missing, %d warning(s).%s\n' "$missing" "$warns" "${disables:+ Missing disables: $disables.}"
exit 0
