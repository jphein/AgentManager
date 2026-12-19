#!/usr/bin/env bash
# local-gate.sh [--known-red STAGE]… — the fork's CI on our own hosts (replaces .github/workflows/ci.yml on this fork;
# upstream's CI is untouched). Same stages, same order as ci.yml: npm ci (root), npm ci (ui), lint, typecheck, test, build.
#
#   bash scripts/local-gate.sh                         # at the repo root, clean tree
#   bash scripts/local-gate.sh --known-red typecheck   # a red already on main, named, never silent
#
# Output: one line per stage, `local-gate <stage> rc=<n> <secs>s`, then ONE verdict line about the exact commit:
#   local-gate <40-hex sha> PASS [known-red <stage>…]   (exit 0)
#   local-gate <40-hex sha> FAIL <stage>…               (exit 1)
# Exit 2: usage, a dirty tree incl. untracked files (the verdict must be about the sha and nothing else), or a known red on an install stage.
# An install failure stops the run (no later stage could mean anything); any other red does not, so every stage reports.
# A --known-red stage that passes is said ("known-red <stage> is green: drop the flag"), so the exception cannot outlive
# its cause unseen. Stage output goes to stderr in full; stdout carries only the lines above.
#
# Node: ci.yml uses Node 20. With mise on PATH the stages run under `mise x node@$LOCAL_GATE_NODE` (default 20);
# LOCAL_GATE_NODE=system uses whatever npm is on PATH (the tests do). Heavy work belongs on a lane host:
#   bash ~/Projects/dreamteam/scripts/heavy-run.sh --wait 7200 --who <lane> -- timeout 1800 bash scripts/local-gate.sh </dev/null
# then post the verdict as the PR's commit status with dreamteam's scripts/local-gate-status.sh.
set -uo pipefail
known=()
usage() { echo "usage: local-gate.sh [--known-red lint|typecheck|test|build]…" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --known-red) [ $# -ge 2 ] || usage
      case "$2" in lint|typecheck|test|build) known+=("$2") ;;
        *) echo "local-gate: --known-red $2: only lint, typecheck, test or build can be a known red" >&2; exit 2 ;; esac
      shift 2 ;;
    *) usage ;;
  esac
done

root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "local-gate: not in a git repo" >&2; exit 2; }
cd "$root" || exit 2
if [ -n "$(git status --porcelain --untracked-files=all)" ]; then   # untracked files can change the build too; ignored ones (node_modules) do not count
  echo "local-gate: the tree has uncommitted or untracked files; the verdict must be about $(git rev-parse --short HEAD) alone" >&2
  exit 2
fi
sha=$(git rev-parse HEAD)

node=${LOCAL_GATE_NODE:-20}
npmx() {   # npmx <args…>: npm under the chosen Node
  if [ "$node" != system ] && command -v mise >/dev/null 2>&1; then mise x "node@$node" -- npm "$@"; else npm "$@"; fi
}
is_known() { local k; for k in "${known[@]}"; do [ "$k" = "$1" ] && return 0; done; return 1; }

failed=() kred=()
stage() {   # stage <name> <dir> <npm args…>: run, print its line, record a red
  local name=$1 dir=$2 t0 rc; shift 2
  t0=$(date +%s)
  (cd "$dir" && npmx "$@") >&2 </dev/null; rc=$?
  echo "local-gate $name rc=$rc $(($(date +%s) - t0))s"
  if [ "$rc" != 0 ]; then
    if is_known "$name"; then kred+=("$name"); else failed+=("$name"); fi
  elif is_known "$name"; then
    echo "local-gate: known-red $name is green: drop the flag"
  fi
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

if [ "${#failed[@]}" -gt 0 ]; then
  echo "local-gate $sha FAIL ${failed[*]}"
  exit 1
fi
if [ "${#kred[@]}" -gt 0 ]; then echo "local-gate $sha PASS known-red ${kred[*]}"; else echo "local-gate $sha PASS"; fi
exit 0
