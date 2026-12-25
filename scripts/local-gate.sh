#!/usr/bin/env bash
# local-gate.sh [<commit>] — the fork's CI on our own hosts (replaces .github/workflows/ci.yml on this fork; upstream's
# CI is untouched). Same stages, same order as ci.yml: npm ci (root), npm ci (ui), lint, typecheck, test, build.
#
#   bash scripts/local-gate.sh            # gates HEAD
#   bash scripts/local-gate.sh <commit>   # gates that commit
#
# The run is ABOUT ONE COMMIT: the stages run in a fresh detached checkout of it (a git worktree under $TMPDIR or
# ~/.cache, removed at exit; cleanup removes this run's own worktree and nothing else), so uncommitted or untracked
# files in your tree cannot reach them, and a checkout or edit elsewhere during the run cannot either.
#
# Workflow: the commit's .github/workflows/ci.yml must be the workflow this script runs (WORKFLOW below), comments,
# blank lines, step names and the node-version value aside. Any other difference (a step added, removed or changed, a
# job, a matrix) is exit 2 until this script is changed to match: never a PASS that skipped what ci.yml would run.
#
# Node: node-version from that ci.yml, as setup-node reads it: 20 or 20.x is any 20, 20.19 is any 20.19.x, 20.19.0 is
# exactly that; anything else (lts/*, an expression) is exit 2. With mise on PATH the node is `mise x node@<version>`'s,
# otherwise PATH's. Its `--version` must match, or the verdict is FAIL node before any stage. That same node binary runs
# the npm installed beside it (never an `npm` found on PATH), and its directory leads the PATH npm starts with. Claimed:
# the checked node runs npm. Not claimed: that a script's own `node` is that one (npm puts node_modules/.bin first).
# Unquoted node-version with a minor part (20.10: YAML reads 20.1) is exit 2; write '20.10'. Host NODE_* and npm_config_*
# environment is dropped (NODE_EXTRA_CA_CERTS excepted: it only adds trust).
#
# npm: no host npm configuration reaches a stage: every npm_config_* variable is dropped and the user and global npmrc
# are empty files of this run. On npm's command line, so not even the commit's own .npmrc can change them: scripts run
# under /bin/sh and install scripts are never ignored. The commit's other .npmrc settings apply, as in CI. Each
# `npm run` script must be defined in package.json and the query that says so must succeed: anything else is a red
# stage, never a silent skip (so if-present, wherever it is set, cannot skip one).
#
# Trust boundary: the commit's own scripts are trusted, as CI trusts them (a script can make any CI pass by exiting 0).
# What is checked is the tree between stages: after EVERY stage the checkout must still be <sha> with no tracked file
# changed, or the run stops with FAIL checkout-changed (a stage that writes sources or moves HEAD cannot hand a different
# tree to the stages after it). An edit made and undone inside one stage is not seen; that needs isolation this script
# does not have.
#
# Output: one line per stage, `local-gate <stage> rc=<n> <secs>s`, then ONE verdict line naming the full sha:
#   local-gate <40-hex sha> PASS            (exit 0)
#   local-gate <40-hex sha> FAIL <stage>…   (exit 1)
# Exit 2: usage, an unknown commit, a ci.yml this script does not run, no npm beside the node, or a checkout that
# cannot be made. An install failure stops the run (no later stage could mean anything); any other red does not, so
# every stage reports. There is no known-red flag: a red already on main is a FAIL here, and merging over it is a
# maintainer's call. Stage output goes to stderr in full; stdout carries only the lines above. Heavy work belongs on a
# lane host:
#   bash ~/Projects/dreamteam/scripts/heavy-run.sh --wait 7200 --who <lane> -- timeout 1800 bash scripts/local-gate.sh </dev/null
# then post the verdict as the PR's commit status with dreamteam's scripts/local-gate-status.sh.
set -uo pipefail
usage() { echo "usage: local-gate.sh [<commit>]" >&2; exit 2; }
[ $# -le 1 ] || usage
rev=${1:-HEAD}
case "$rev" in -*) usage ;; esac
# Host environment that node or npm consume: every npm_config_* (any case), and every NODE_* but NODE_EXTRA_CA_CERTS.
# NODE_OPTIONS (a --require preload can exit 0 for npm), NODE_PATH, NODE_ENV (production skips devDependencies),
# NODE_TLS_REJECT_UNAUTHORIZED, NODE_PRESERVE_SYMLINKS and the rest change what runs or what is trusted; CI has none.
# NODE_EXTRA_CA_CERTS only adds trusted CAs (a proxy's), so it stays. Cleared before node is first run.
for v in $(compgen -e); do
  case "${v,,}" in npm_config_*) unset "$v" ;; esac
  case "$v" in NODE_EXTRA_CA_CERTS) ;; NODE_*) unset "$v" ;; esac
done

root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "local-gate: not in a git repo" >&2; exit 2; }
sha=$(git -C "$root" rev-parse --verify -q "$rev^{commit}") || { echo "local-gate: $rev is not a commit" >&2; exit 2; }

WORKFLOW=$(cat <<'YML'
name: *
on:
  pull_request:
    branches:
      - main
  push:
    branches:
      - main
jobs:
  ci:
    name: *
    runs-on: ubuntu-latest
    steps:
      - name: *
        uses: actions/checkout@v4
      - name: *
        uses: actions/setup-node@v4
        with:
          node-version: *
          cache: npm
      - name: *
        run: npm ci
      - name: *
        working-directory: ui
        run: npm ci
      - name: *
        run: npm run lint
      - name: *
        run: npm run typecheck
      - name: *
        run: npm test
      - name: *
        run: npm run build
YML
)
canon() { sed -E -e 's/\r$//' -e 's/[[:space:]]+$//' -e '/^[[:space:]]*(#|$)/d' \
                 -e 's/^([[:space:]]*(- )?name:).*/\1 */' -e 's/^([[:space:]]*node-version:).*/\1 */'; }
yml=$(git -C "$root" show "$sha:.github/workflows/ci.yml" 2>/dev/null) ||
  { echo "local-gate: no .github/workflows/ci.yml at $sha" >&2; exit 2; }
if [ "$(canon <<<"$yml")" != "$WORKFLOW" ]; then
  echo "local-gate: .github/workflows/ci.yml at $sha is not the workflow this script runs; change scripts/local-gate.sh to match it" >&2
  exit 2
fi
want=$(sed -nE 's/\r$//; s/^[[:space:]]*node-version:[[:space:]]*//p' <<<"$yml")
want=${want%"${want##*[![:space:]]}"}
# GitHub reads the workflow as YAML: an unquoted 20.10 is the number 20.1. Refuse an unquoted decimal with a minor part
# (quoted, 20.x, an integer major and a three-part version are all strings or integers: read exactly).
if [[ "$want" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "local-gate: node-version $want in ci.yml at $sha is an unquoted YAML number (20.10 reads as 20.1); quote it: '$want'" >&2
  exit 2
fi
want=${want#[\"\']}; want=${want%[\"\']}; want=${want%.x}
[[ "$want" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] ||
  { echo "local-gate: node-version '$want' in ci.yml at $sha is not a version this script reads (20, 20.x, 20.19, 20.19.0)" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-$HOME/.cache}/local-gate.XXXXXX") || exit 2
src=$tmp/src made= adm= admgit= srcid= npmids=
# cleanup removes this run's worktree only, never a prune (which would drop other worktrees' stale registrations). It
# does so by PATH only while $src is still the directory created (not a symlink, same device:inode): a stage that
# renamed it and left a symlink to another worktree would otherwise make git remove THAT one. Otherwise it deletes this
# run's own administrative entry (recorded at creation; only while its gitdir file still names $src/.git) and the temp
# dir, and touches nothing else.
cleanup() {
  cd "$root" 2>/dev/null || cd /       # out of the checkout first: a program started after its removal (a /bin/sh
                                       # wrapper such as an rm stand-in) would otherwise start in a deleted directory
  if [ -n "$made" ]; then
    if [ ! -L "$src" ] && [ "$(stat -c %d:%i "$src" 2>/dev/null)" = "$srcid" ]; then
      git -C "$root" worktree remove -f -f "$src" >/dev/null 2>&1
    else
      echo "local-gate: $src is no longer the checkout this run made; removing only its own registration" >&2
    fi
    if [ -d "$adm" ] && [ ! -L "$adm" ] && [ "$(cat "$adm/gitdir" 2>/dev/null)" = "$admgit" ]; then rm -rf "$adm"; fi
  fi
  # The temp dir is never removed recursively (xreview #6 r4: a stage that moved another worktree's directory to $src
  # would have it deleted with the temp dir). Only what this run made goes: its checkout, found by device:inode under
  # whatever name a stage left it; its two npmrc files, by device:inode; symlinks (unlinking one never touches its
  # target). Anything else stays, and so does the temp dir, with one line saying so.
  local e id
  for e in "$tmp"/* "$tmp"/.[!.]* "$tmp"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    if [ -L "$e" ]; then rm -f -- "$e"; continue; fi
    id=$(stat -c %d:%i -- "$e" 2>/dev/null) || continue
    if [ -d "$e" ] && [ -n "$srcid" ] && [ "$id" = "$srcid" ]; then rm -rf -- "$e"
    elif [ -f "$e" ] && [ -n "$npmids" ]; then
      case " $npmids " in *" $id "*) rm -f -- "$e" ;; esac
    fi
  done
  rmdir -- "$tmp" 2>/dev/null || echo "local-gate: left $tmp: it holds something this run did not make" >&2
}
trap cleanup EXIT
git -C "$root" worktree add -q --detach "$src" "$sha" >&2 || { echo "local-gate: cannot check out $sha" >&2; exit 2; }
made=1
adm=$(git -C "$src" rev-parse --absolute-git-dir 2>/dev/null) && admgit=$(cat "$adm/gitdir" 2>/dev/null) &&
  srcid=$(stat -c %d:%i "$src" 2>/dev/null) && [ -n "$admgit" ] && [ -n "$srcid" ] || { echo "local-gate: cannot identify the checkout made" >&2; exit 2; }
cd "$src" || exit 2
: >"$tmp/user.npmrc"; : >"$tmp/global.npmrc"
npmids="$(stat -c %d:%i "$tmp/user.npmrc") $(stat -c %d:%i "$tmp/global.npmrc")" || exit 2

failed=()
verdict() {
  if [ "${#failed[@]}" -gt 0 ]; then echo "local-gate $sha FAIL ${failed[*]}"; exit 1; fi
  echo "local-gate $sha PASS"; exit 0
}
runx() {   # runx <cmd…>: under ci.yml's node when mise is on PATH
  if command -v mise >/dev/null 2>&1; then mise x "node@$want" -- "$@"; else "$@"; fi
}
nodebin=$(runx node -p process.execPath 2>/dev/null) || nodebin=
case "$nodebin" in /*) got=$("$nodebin" --version 2>/dev/null) || got="(no node)" ;; *) got="(no node)" ;; esac
v=${got#v}
if [ "$v" != "$want" ] && [ "${v#"$want".}" = "$v" ]; then
  echo "local-gate: node $got is not ci.yml's $want" >&2
  failed+=(node); verdict
fi
nodedir=${nodebin%/*}
npmcli=$nodedir/../lib/node_modules/npm/bin/npm-cli.js
[ -f "$npmcli" ] || { echo "local-gate: no npm beside $nodebin" >&2; exit 2; }
npmx() {   # npmx <npm args…>: the checked node runs its own npm, with no host config
  PATH="$nodedir:$PATH" "$nodebin" "$npmcli" --userconfig="$tmp/user.npmrc" --globalconfig="$tmp/global.npmrc" \
    --script-shell=/bin/sh --ignore-scripts=false "$@"
}
same_tree() {   # still $sha, no tracked file changed (build output is ignored), and the checkout is still at its path
  local now st
  [ ! -L "$src" ] && [ "$(stat -c %d:%i "$src" 2>/dev/null)" = "$srcid" ] && [ "$(stat -c %d:%i . 2>/dev/null)" = "$srcid" ] &&
  now=$(git rev-parse HEAD 2>/dev/null) && st=$(git status --porcelain --untracked-files=no 2>/dev/null) &&
    [ "$now" = "$sha" ] && [ -z "$st" ]
}

stage() {   # stage <name> <dir> <npm args…>: run, print its line, record a red; stop the run if the tree moved
  local name=$1 dir=$2 t0 rc= def script=; shift 2
  case "$1" in run) script=$2 ;; test) script=test ;; esac
  t0=$(date +%s)
  if [ -n "$script" ]; then
    def=$(cd "$dir" && npmx pkg get "scripts.$script" 2>/dev/null </dev/null) || def=
    case "$def" in
      \"?*\") ;;
      *) echo "local-gate: package.json defines no \"$script\" script (npm pkg get: ${def:-no answer})" >&2; rc=127 ;;
    esac
  fi
  if [ -z "$rc" ]; then (cd "$dir" && npmx "$@") >&2 </dev/null; rc=$?; fi
  echo "local-gate $name rc=$rc $(($(date +%s) - t0))s"
  [ "$rc" = 0 ] || failed+=("$name")
  if ! same_tree; then
    echo "local-gate: after $name the checkout is no longer $sha with its tracked files unchanged" >&2
    failed+=(checkout-changed); verdict
  fi
  return "$rc"
}

if ! stage ci-root . ci || ! stage ci-ui ui ci; then verdict; fi
stage lint . run lint
stage typecheck . run typecheck
stage test . test
stage build . run build
verdict
