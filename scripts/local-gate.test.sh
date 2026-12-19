#!/usr/bin/env bash
# Tests for scripts/local-gate.sh. Hermetic: npm is a stub on PATH (no install, no network), each case runs
# in a throwaway git repo, and the stub's exit code per stage comes from STUB_FAIL (space-separated stage names).
#   bash scripts/local-gate.test.sh        # last line: "local-gate tests: N pass, 0 fail"
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gate="$here/local-gate.sh"
work=$(mktemp -d "${TMPDIR:-$HOME/.cache}/local-gate-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
no() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     | /'; }

# npm stub: `npm ci`, `npm run <x>`, `npm test`; the stage name is ci-root / ci-ui / lint / typecheck / test / build.
mkdir -p "$work/bin"
cat >"$work/bin/npm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ci) if [ "$(basename "$PWD")" = ui ]; then s=ci-ui; else s=ci-root; fi ;;
  test) s=test ;;
  run) s=$2 ;;
  *) s=$1 ;;
esac
echo "$s" >>"$STUB_LOG"
for f in $STUB_FAIL; do [ "$f" = "$s" ] && { echo "stub: $s failed" >&2; exit 3; }; done
echo "stub: $s ok"
EOF
chmod +x "$work/bin/npm"

mkrepo() {   # mkrepo <dir>: a git repo with one commit and a ui/ dir
  mkdir -p "$1/ui" && git -C "$1" init -q && echo x >"$1/a" && echo '{}' >"$1/ui/package.json" &&
    git -C "$1" add a ui/package.json && git -C "$1" -c user.name=t -c user.email=t@t commit -qm init
}
run() {   # run <repo> [args…]: gate with the stub npm; sets out, rc
  local repo=$1; shift
  out=$(cd "$repo" && PATH="$work/bin:$PATH" LOCAL_GATE_NODE=system STUB_LOG="$work/log" STUB_FAIL="${STUB_FAIL:-}" \
        bash "$gate" "$@" 2>&1 </dev/null); rc=$?
}

# 1. all stages pass → exit 0, one line per stage in CI order, a PASS line naming the full sha
r=$work/r1; mkrepo "$r"; : >"$work/log"; STUB_FAIL= run "$r"
sha=$(git -C "$r" rev-parse HEAD)
stages=$(grep -oE '^local-gate [a-z-]+ rc=' <<<"$out" | awk '{print $2}' | tr '\n' ' ')
[ "$rc" = 0 ] && ok "all pass exits 0" || no "all pass exits 0 (rc=$rc)" "$out"
[ "$stages" = "ci-root ci-ui lint typecheck test build " ] && ok "one line per stage, CI order" || no "stage lines: '$stages'" "$out"
grep -qx "local-gate $sha PASS" <<<"$out" && ok "PASS line names the full sha" || no "PASS line" "$out"

# 2. a failing stage → exit 1, later stages still run, the FAIL line lists it
: >"$work/log"; STUB_FAIL=typecheck run "$r"
[ "$rc" = 1 ] && ok "failing stage exits 1" || no "failing stage exits 1 (rc=$rc)" "$out"
grep -q '^local-gate typecheck rc=3 ' <<<"$out" && ok "the stage line carries its rc" || no "typecheck rc line" "$out"
grep -qx 'build' "$work/log" && ok "later stages still run" || no "build did not run after typecheck failed" "$(cat "$work/log")"
grep -qx "local-gate $sha FAIL typecheck" <<<"$out" && ok "FAIL line lists the stage" || no "FAIL line" "$out"

# 2b. every non-install stage: its red never stops the stages after it
for s in lint typecheck test build; do
  : >"$work/log"; STUB_FAIL=$s run "$r"
  ran=$(tr '\n' ' ' <"$work/log")
  [ "$rc" = 1 ] && [ "$ran" = "ci-root ci-ui lint typecheck test build " ] && grep -qx "local-gate $sha FAIL $s" <<<"$out" &&
    ok "red $s: every stage still runs" || no "red $s: ran '$ran' rc=$rc" "$out"
done

# 3. an install failure stops the run: nothing after it can mean anything
: >"$work/log"; STUB_FAIL=ci-root run "$r"
[ "$rc" = 1 ] && ok "install failure exits 1" || no "install failure exits 1 (rc=$rc)" "$out"
grep -qx 'lint' "$work/log" && no "lint ran after a failed install" "$(cat "$work/log")" || ok "no stage after a failed install"

# 4. known red: --known-red typecheck turns that stage's red into a named KNOWN line, never a PASS for anything else
: >"$work/log"; STUB_FAIL=typecheck run "$r" --known-red typecheck
[ "$rc" = 0 ] && ok "known red alone exits 0" || no "known red alone exits 0 (rc=$rc)" "$out"
grep -qx "local-gate $sha PASS known-red typecheck" <<<"$out" && ok "PASS line names the known red" || no "known-red PASS line" "$out"
: >"$work/log"; STUB_FAIL="typecheck test" run "$r" --known-red typecheck
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL test" <<<"$out" && ok "known red does not hide another red" || no "known red hid test (rc=$rc)" "$out"
: >"$work/log"; STUB_FAIL= run "$r" --known-red typecheck
grep -q 'known-red typecheck is green' <<<"$out" && ok "a known red that went green is said" || no "known red went green unsaid" "$out"
: >"$work/log"; STUB_FAIL= run "$r" --known-red ci-root
[ "$rc" = 2 ] && ok "install stages cannot be known red" || no "known-red ci-root accepted (rc=$rc)" "$out"

# 5. a dirty tree is refused: the line must be about the sha, nothing else
echo y >>"$r/a"; : >"$work/log"; STUB_FAIL= run "$r"
[ "$rc" = 2 ] && ok "dirty tree refused (exit 2)" || no "dirty tree refused (rc=$rc)" "$out"
[ -s "$work/log" ] && no "a stage ran on a dirty tree" "$(cat "$work/log")" || ok "nothing ran on a dirty tree"
git -C "$r" checkout -q -- a
# an untracked (not ignored) file can change lint, test or build: refused too; an ignored one (node_modules) is fine
echo z >"$r/stray.ts"; : >"$work/log"; STUB_FAIL= run "$r"
[ "$rc" = 2 ] && [ ! -s "$work/log" ] && ok "untracked file refused" || no "untracked file refused (rc=$rc)" "$out"
rm -f "$r/stray.ts"; echo node_modules/ >"$r/.git/info/exclude"; mkdir -p "$r/node_modules"; echo y >"$r/node_modules/x"
: >"$work/log"; STUB_FAIL= run "$r"
[ "$rc" = 0 ] && ok "ignored files do not block" || no "ignored node_modules blocked (rc=$rc)" "$out"

# 6. unknown option → usage, exit 2
STUB_FAIL= run "$r" --bogus
[ "$rc" = 2 ] && ok "unknown option exits 2" || no "unknown option (rc=$rc)" "$out"

echo "local-gate tests: $pass pass, $fail fail"
[ "$fail" = 0 ]
