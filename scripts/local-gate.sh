#!/usr/bin/env bash
# local-gate.sh [<commit>] — the fork's CI on our own hosts (replaces .github/workflows/ci.yml on this fork; upstream's
# CI is untouched). Same stages, same order as ci.yml: npm ci (root), npm ci (ui), lint, typecheck, test, build.
#
#   bash scripts/local-gate.sh            # gates HEAD
#   bash scripts/local-gate.sh <commit>   # gates that commit
#
# The run is ABOUT ONE COMMIT: the stages run in a fresh detached checkout of it (a git worktree under $TMPDIR or
# ~/.cache, removed at exit), so uncommitted or untracked files in your tree cannot reach them, and a checkout or edit
# elsewhere during the run cannot either. When the stages end, the checkout must still be that commit with no tracked
# file changed (a stage that edits sources is caught: FAIL checkout-changed).
#
# Output: one line per stage, `local-gate <stage> rc=<n> <secs>s`, then ONE verdict line naming the full sha:
#   local-gate <40-hex sha> PASS            (exit 0)
#   local-gate <40-hex sha> FAIL <stage>…   (exit 1)
# Exit 2: usage, an unknown commit, no node-version in the commit's ci.yml, or a checkout that cannot be made.
# An install failure stops the run (no later stage could mean anything); any other red does not, so every stage reports.
# There is no known-red flag: a red already on main is a FAIL here, and merging over it is a maintainer's call.
#
# Node: the major comes from `node-version:` in the commit's .github/workflows/ci.yml. With mise on PATH every npm runs
# under `mise x node@<major>`; either way `node --version` must report that major, or the verdict is FAIL node before any
# stage. npm settings that turn a stage into a no-op are forced off (if-present, ignore-scripts), and each `npm run`
# script must be defined in package.json: a missing one is a red stage, never a silent skip. Stage output goes to stderr
# in full; stdout carries only the lines above. Heavy work belongs on a lane host:
#   bash ~/Projects/dreamteam/scripts/heavy-run.sh --wait 7200 --who <lane> -- timeout 1800 bash scripts/local-gate.sh </dev/null
# then post the verdict as the PR's commit status with dreamteam's scripts/local-gate-status.sh.
set -uo pipefail
usage() { echo "usage: local-gate.sh [<commit>]" >&2; exit 2; }
[ $# -le 1 ] || usage
rev=${1:-HEAD}
case "$rev" in -*) usage ;; esac

root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "local-gate: not in a git repo" >&2; exit 2; }
sha=$(git -C "$root" rev-parse --verify -q "$rev^{commit}") || { echo "local-gate: $rev is not a commit" >&2; exit 2; }
want=$(git -C "$root" show "$sha:.github/workflows/ci.yml" 2>/dev/null |
       sed -nE "s/^[[:space:]]*node-version:[[:space:]]*[\"']?([0-9]+).*/\1/p" | head -n 1)
[ -n "$want" ] || { echo "local-gate: no node-version in .github/workflows/ci.yml at $sha" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-$HOME/.cache}/local-gate.XXXXXX") || exit 2
src=$tmp/src
cleanup() { git -C "$root" worktree remove --force "$src" >/dev/null 2>&1; git -C "$root" worktree prune >/dev/null 2>&1; rm -rf "$tmp"; }
trap cleanup EXIT
git -C "$root" worktree add -q --detach "$src" "$sha" >&2 || { echo "local-gate: cannot check out $sha" >&2; exit 2; }
cd "$src" || exit 2

export npm_config_if_present=false npm_config_ignore_scripts=false
runx() {   # runx <cmd…>: under the ci.yml Node when mise is on PATH
  if command -v mise >/dev/null 2>&1; then mise x "node@$want" -- "$@"; else "$@"; fi
}
got=$(runx node --version 2>/dev/null) || got="(no node)"
major=${got#v}; major=${major%%.*}
if [ "$major" != "$want" ]; then
  echo "local-gate: node $got is not ci.yml's $want" >&2
  echo "local-gate $sha FAIL node"; exit 1
fi

failed=()
stage() {   # stage <name> <dir> <npm args…>: run, print its line, record a red
  local name=$1 dir=$2 t0 rc script=; shift 2
  case "$1" in run) script=$2 ;; test) script=test ;; esac
  t0=$(date +%s)
  if [ -n "$script" ] && [ "$(cd "$dir" && runx npm pkg get "scripts.$script" 2>/dev/null)" = "{}" ]; then
    echo "local-gate: package.json defines no \"$script\" script" >&2; rc=127
  else
    (cd "$dir" && runx npm "$@") >&2 </dev/null; rc=$?
  fi
  echo "local-gate $name rc=$rc $(($(date +%s) - t0))s"
  [ "$rc" = 0 ] || failed+=("$name")
  return "$rc"
}

if ! stage ci-root . ci || ! stage ci-ui ui ci; then
  echo "local-gate $sha FAIL ${failed[*]}"
  exit 1
fi
stage lint . run lint
stage typecheck . run typecheck
stage test . test
stage build . run build

# the verdict names $sha: the checkout must still be it, and no tracked file may have changed (build output is ignored)
now=$(git rev-parse HEAD 2>/dev/null) && st=$(git status --porcelain --untracked-files=no 2>/dev/null) || now=
if [ "$now" != "$sha" ] || [ -n "$st" ]; then
  echo "local-gate: the checkout is no longer $sha with its tracked files unchanged" >&2
  failed+=(checkout-changed)
fi

if [ "${#failed[@]}" -gt 0 ]; then
  echo "local-gate $sha FAIL ${failed[*]}"
  exit 1
fi
echo "local-gate $sha PASS"
exit 0
