#!/usr/bin/env bash
# Tests for scripts/local-gate.sh. Hermetic: npm, node and mise are stubs, PATH is only the stubs + /usr/bin:/bin (so a
# real mise or Node on the host is never used), each case runs in a throwaway git repo, and the stub npm's exit code per
# stage comes from STUB_FAIL (space-separated stage names).
#   bash scripts/local-gate.test.sh        # last line: "local-gate tests: N pass, 0 fail"
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gate="$here/local-gate.sh"
work=$(mktemp -d "${TMPDIR:-$HOME/.cache}/local-gate-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
no() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     | /'; }

# npm stub: `npm ci`, `npm run <x>`, `npm test`, `npm pkg get scripts.<x>`; stage names ci-root / ci-ui / lint /
# typecheck / test / build. STUB_SCRIPTS lists the scripts package.json defines; STUB_TAMPER edits a tracked file and
# STUB_MOVE checks out another commit during the named stage; ci-root writes what it saw to STUB_ENV.
mkdir -p "$work/bin" "$work/bin-mise" "$work/tmp"
cat >"$work/bin/npm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ci) if [ "$(basename "$PWD")" = ui ]; then s=ci-ui; else s=ci-root; fi ;;
  test) s=test ;;
  run) s=$2 ;;
  pkg) n=${3#scripts.}
       for x in ${STUB_SCRIPTS-lint typecheck test build}; do [ "$x" = "$n" ] && { echo "\"stub $n\""; exit 0; }; done
       echo "{}"; exit 0 ;;
  *) s=$1 ;;
esac
echo "$s" >>"$STUB_LOG"
[ "$s" = ci-root ] && echo "content=$(cat a) if_present=${npm_config_if_present-unset} ignore_scripts=${npm_config_ignore_scripts-unset}" >>"$STUB_ENV"
for t in ${STUB_TAMPER:-}; do [ "$t" = "$s" ] && echo tampered >>a; done
for t in ${STUB_MOVE:-}; do [ "$t" = "$s" ] && git checkout -q --detach HEAD~1; done
for f in ${STUB_FAIL:-}; do [ "$f" = "$s" ] && { echo "stub: $s failed" >&2; exit 3; }; done
echo "stub: $s ok"
EOF
printf '#!/usr/bin/env bash\n[ "$1" = --version ] && echo "${STUB_NODE:-v20.11.1}"\n' >"$work/bin/node"
cat >"$work/bin-mise/mise" <<'EOF'
#!/usr/bin/env bash
echo "mise $*" >>"$STUB_MISE_LOG"
[ "$1" = x ] && [ "$3" = -- ] || exit 9
shift 3; exec "$@"
EOF
chmod +x "$work/bin/npm" "$work/bin/node" "$work/bin-mise/mise"
P="$work/bin:/usr/bin:/bin"

mkrepo() {   # mkrepo <dir> [node-version line]: a git repo with two commits, ci.yml and a ui/ dir
  mkdir -p "$1/ui" "$1/.github/workflows" && git -C "$1" init -q &&
    printf 'jobs:\n  ci:\n    steps:\n      - uses: actions/setup-node@v4\n        with:\n%s\n' \
      "${2-          node-version: 20}" >"$1/.github/workflows/ci.yml" &&
    echo old >"$1/a" && echo '{}' >"$1/ui/package.json" && git -C "$1" add -A &&
    git -C "$1" -c user.name=t -c user.email=t@t commit -qm one &&
    echo x >"$1/a" && git -C "$1" -c user.name=t -c user.email=t@t commit -qam two
}
run() {   # run <repo> [args…]: gate with the stubs; sets out, rc. PATH and extra env come from the caller's env vars
  local repo=$1; shift
  : >"$work/log"; : >"$work/env"; : >"$work/mise"
  out=$(cd "$repo" && env PATH="${RUNPATH:-$P}" TMPDIR="$work/tmp" STUB_LOG="$work/log" STUB_ENV="$work/env" \
        STUB_MISE_LOG="$work/mise" ${RUNENV:-} bash "$gate" "$@" 2>&1 </dev/null); rc=$?
}
log() { tr '\n' ' ' <"$work/log"; }

# 1. all stages pass → exit 0, one line per stage in CI order, a PASS line naming the full sha
r=$work/r1; mkrepo "$r"; run "$r"
sha=$(git -C "$r" rev-parse HEAD)
stages=$(grep -oE '^local-gate [a-z-]+ rc=' <<<"$out" | awk '{print $2}' | tr '\n' ' ')
[ "$rc" = 0 ] && ok "all pass exits 0" || no "all pass exits 0 (rc=$rc)" "$out"
[ "$stages" = "ci-root ci-ui lint typecheck test build " ] && ok "one line per stage, CI order" || no "stage lines: '$stages'" "$out"
grep -qx "local-gate $sha PASS" <<<"$out" && ok "PASS line names the full sha" || no "PASS line" "$out"

# 2. a failing stage → exit 1, later stages still run, the FAIL line lists it
RUNENV="STUB_FAIL=typecheck" run "$r"
[ "$rc" = 1 ] && ok "failing stage exits 1" || no "failing stage exits 1 (rc=$rc)" "$out"
grep -q '^local-gate typecheck rc=3 ' <<<"$out" && ok "the stage line carries its rc" || no "typecheck rc line" "$out"
grep -qx "local-gate $sha FAIL typecheck" <<<"$out" && ok "FAIL line lists the stage" || no "FAIL line" "$out"
# 2b. every non-install stage: its red never stops the stages after it
for s in lint typecheck test build; do
  RUNENV="STUB_FAIL=$s" run "$r"
  [ "$rc" = 1 ] && [ "$(log)" = "ci-root ci-ui lint typecheck test build " ] && grep -qx "local-gate $sha FAIL $s" <<<"$out" &&
    ok "red $s: every stage still runs" || no "red $s: ran '$(log)' rc=$rc" "$out"
done

# 3. an install failure stops the run: nothing after it can mean anything (root and ui, each asserted exactly)
RUNENV="STUB_FAIL=ci-root" run "$r"
[ "$rc" = 1 ] && [ "$(log)" = "ci-root " ] && grep -qx "local-gate $sha FAIL ci-root" <<<"$out" &&
  ok "root install failure: exit 1, no stage after it" || no "root install failure: ran '$(log)' rc=$rc" "$out"
RUNENV="STUB_FAIL=ci-ui" run "$r"
[ "$rc" = 1 ] && [ "$(log)" = "ci-root ci-ui " ] && grep -qx "local-gate $sha FAIL ci-ui" <<<"$out" &&
  ok "ui install failure: exit 1, no stage after it" || no "ui install failure: ran '$(log)' rc=$rc" "$out"
r3=$work/r3; mkrepo "$r3"; git -C "$r3" rm -rq ui; git -C "$r3" -c user.name=t -c user.email=t@t commit -qm noui
run "$r3"
[ "$rc" = 1 ] && [ "$(log)" = "ci-root " ] && grep -qx "local-gate $(git -C "$r3" rev-parse HEAD) FAIL ci-ui" <<<"$out" &&
  ok "a missing ui/ is a ci-ui failure that stops the run" || no "missing ui/: ran '$(log)' rc=$rc" "$out"

# 4. Node: the major comes from ci.yml at the commit; any other major on the runner is a FAIL before any stage
RUNENV="STUB_NODE=v22.3.0" run "$r"
[ "$rc" = 1 ] && [ -z "$(log)" ] && grep -qx "local-gate $sha FAIL node" <<<"$out" &&
  ok "node 22 where ci.yml says 20: FAIL node, nothing runs" || no "node 22 accepted (rc=$rc, ran '$(log)')" "$out"
r4=$work/r4; mkrepo "$r4" "          node-version: '18'"
RUNENV="STUB_NODE=v18.20.0" run "$r4"
[ "$rc" = 0 ] && ok "the node major is read from ci.yml (18 there, 18 here: PASS)" || no "ci.yml node 18 (rc=$rc)" "$out"
r5=$work/r5; mkrepo "$r5" "          cache: npm"
run "$r5"
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "no node-version in ci.yml: exit 2, nothing runs" || no "no node-version (rc=$rc)" "$out"
# 4b. with mise on PATH every npm and the node check run under mise x node@<ci.yml major>
RUNPATH="$work/bin-mise:$P" run "$r"
[ "$rc" = 0 ] && grep -qx "mise x node@20 -- node --version" "$work/mise" && grep -qx "mise x node@20 -- npm ci" "$work/mise" &&
  grep -qx "mise x node@20 -- npm run build" "$work/mise" && ok "mise present: node and npm run under node@20" ||
  no "mise use (rc=$rc)" "$(cat "$work/mise")"

# 5. npm settings that skip work are forced off; a script package.json does not define is a red, never a skip
RUNENV="npm_config_if_present=true npm_config_ignore_scripts=true" run "$r"
grep -q "if_present=false ignore_scripts=false" "$work/env" && ok "ambient if-present / ignore-scripts are forced off" ||
  no "npm config reached the stages" "$(cat "$work/env")"
RUNENV="npm_config_if_present=true" STUB_SCRIPTS="lint test build" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL typecheck" <<<"$out" && ! grep -qx typecheck "$work/log" &&
  grep -qx build "$work/log" && ok "a missing script is a red stage (not run, later stages run)" ||
  no "missing script (rc=$rc, ran '$(log)')" "$out"

# 6. the run uses a clean checkout of the commit: a dirty main tree changes nothing and is left as it was
echo y >"$r/a"; echo z >"$r/stray.ts"; run "$r"
[ "$rc" = 0 ] && grep -q "^content=x " "$work/env" && grep -qx "local-gate $sha PASS" <<<"$out" &&
  ok "a dirty main tree: the stages see the commit's files" || no "dirty main tree (rc=$rc)" "$out$(cat "$work/env")"
[ "$(cat "$r/a")" = y ] && [ -f "$r/stray.ts" ] && ok "the main tree is left untouched" || no "main tree changed"
git -C "$r" checkout -q -- a; rm -f "$r/stray.ts"
# 6b. a commit argument gates that commit
old=$(git -C "$r" rev-parse HEAD~1); run "$r" HEAD~1
[ "$rc" = 0 ] && grep -qx "local-gate $old PASS" <<<"$out" && grep -q "^content=old " "$work/env" &&
  ok "a commit argument gates that commit" || no "commit argument (rc=$rc)" "$out"
run "$r" no-such-rev
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "an unknown commit: exit 2" || no "unknown commit (rc=$rc)" "$out"
# 6c. the checkout must still be the commit, tracked files unchanged, when the verdict is written
RUNENV="STUB_TAMPER=lint" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL checkout-changed" <<<"$out" && ok "a tracked file edited mid-run: FAIL" ||
  no "tamper (rc=$rc)" "$out"
RUNENV="STUB_MOVE=test" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL checkout-changed" <<<"$out" && ok "another commit checked out mid-run: FAIL" ||
  no "move (rc=$rc)" "$out"
# 6d. nothing is left behind: no worktree registered, no temp dir
[ "$(git -C "$r" worktree list | wc -l)" = 1 ] && [ -z "$(ls -A "$work/tmp")" ] && ok "the checkout is removed after each run" ||
  no "leftovers: $(git -C "$r" worktree list) / $(ls -A "$work/tmp")"

# 7. usage
run "$r" --bogus
[ "$rc" = 2 ] && grep -q "^usage: local-gate.sh" <<<"$out" && ok "a dash argument is a usage error (exit 2), never handed to git" ||
  no "unknown option (rc=$rc)" "$out"
run "$r" HEAD HEAD
[ "$rc" = 2 ] && ok "two commits exit 2" || no "two commits (rc=$rc)" "$out"
run "$r" --known-red typecheck
[ "$rc" = 2 ] && ok "--known-red is gone (exit 2): a red on main needs the lead's word, not a flag" || no "--known-red accepted (rc=$rc)" "$out"

echo "local-gate tests: $pass pass, $fail fail"
[ "$fail" = 0 ]
