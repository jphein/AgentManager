#!/usr/bin/env bash
# Tests for scripts/local-gate.sh. Hermetic: node, npm and mise are stubs, PATH is only the stubs + /usr/bin:/bin (so a
# real mise or Node on the host is never used), HOME is a throwaway dir (no host npmrc), and each case runs in a
# throwaway git repo whose package.json and ci.yml are committed like the real ones (ci.yml IS this repo's own file).
#   bash scripts/local-gate.test.sh        # last line: "local-gate tests: N pass, 0 fail"
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gate="$here/local-gate.sh"
realci="$here/../.github/workflows/ci.yml"
work=$(mktemp -d "${TMPDIR:-$HOME/.cache}/local-gate-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
no() { fail=$((fail + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     | /'; }

# A toolchain is <dir>/bin/node + <dir>/bin/npm + <dir>/lib/node_modules/npm/bin/npm-cli.js, laid out like a Node
# release. The stub node answers --version and `-p process.execPath` (its own resolved path, as the real one does),
# applies NODE_OPTIONS --require=<file> (the file is sourced first, so one that exits 0 ends the "program" with 0), and
# otherwise runs the given file with bash, exporting STUB_NODE_RAN=<its version>.
mktc() {   # mktc <dir> <version text, may be a ${…} expression> [npm launcher's node]
  mkdir -p "$1/bin" "$1/lib/node_modules/npm/bin"
  cat >"$1/bin/node" <<EOF
#!/usr/bin/env bash
v=$2
case "\${1-}" in
  --version) echo "\$v"; exit 0 ;;
  -p) [ "\${2-}" = process.execPath ] && { readlink -f "\$0"; exit 0; }; exit 9 ;;
esac
for o in \${NODE_OPTIONS-}; do case "\$o" in --require=*) . "\${o#--require=}" ;; esac; done
export STUB_NODE_RAN="\$v"
exec bash "\$@"
EOF
  printf '#!/usr/bin/env bash\nd=$(dirname "$(readlink -f "$0")")\nexec %s "$d/../lib/node_modules/npm/bin/npm-cli.js" "$@"\n' \
    "${3:-\"\$d/node\"}" >"$1/bin/npm"
  cp "$work/npm-cli.js" "$1/lib/node_modules/npm/bin/npm-cli.js"
  chmod +x "$1/bin/node" "$1/bin/npm"
}

# The npm stub, run by a stub node. Config is resolved the way npm resolves it (the cases in the npm probe of this PR):
# the command line, then npm_config_* in the environment (any case), then the project's .npmrc, then the user npmrc
# (--userconfig, else $HOME/.npmrc), then the global npmrc (--globalconfig, else <prefix>/etc/npmrc), then npm's default. Keys modelled:
# script-shell, if-present, ignore-scripts, node-options. `npm ci` runs the stage hook (and a "prepare" script unless
# ignore-scripts); `npm run x` / `npm test` run the package.json script with `<script-shell> -c`; `npm pkg get`
# prints the script as JSON or {}. Every invocation logs the node that ran it to STUB_NODELOG.
mkdir -p "$work/home" "$work/tmp"
cat >"$work/npm-cli.js" <<'EOF'
me=$(readlink -f "${BASH_SOURCE[0]}")
opts=() pos=()
for a in "$@"; do case "$a" in --*) opts+=("$a") ;; *) pos+=("$a") ;; esac; done
cfg() {   # cfg <key> <default>
  local k=$1 a n f e=npm_config_${1//-/_}
  for a in "${opts[@]}"; do case "$a" in --"$k"=*) printf '%s\n' "${a#--"$k"=}"; return ;; esac; done
  for n in $(compgen -e); do [ "${n,,}" = "$e" ] && { printf '%s\n' "${!n}"; return; }; done
  for f in "$PWD/.npmrc" "$(cfgfile userconfig "$HOME/.npmrc")" "$(cfgfile globalconfig "${me%/lib/node_modules/npm/bin/npm-cli.js}/etc/npmrc")"; do
    [ -f "$f" ] && grep -q "^$k=" "$f" && { sed -n "s/^$k=//p" "$f" | head -n 1; return; }
  done
  printf '%s\n' "$2"
}
cfgfile() { local a n e=npm_config_$1
  for a in "${opts[@]}"; do case "$a" in --"$1"=*) printf '%s\n' "${a#--"$1"=}"; return ;; esac; done
  for n in $(compgen -e); do [ "${n,,}" = "$e" ] && { printf '%s\n' "${!n}"; return; }; done
  printf '%s\n' "$2"; }
script() { python3 -I -c 'import json,sys; s=json.load(open("package.json")).get("scripts",{}); n=sys.argv[1]
print(json.dumps(s[n]) if n in s else "{}")' "$1"; }
runscript() {   # runscript <name>: the way npm runs a package.json script
  local body; body=$(script "$1") || exit 1
  [ "$body" = "{}" ] && { [ "$(cfg if-present false)" = true ] && exit 0; echo "npm error Missing script: \"$1\"" >&2; exit 1; }
  body=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1]))' "$body")
  local no; no=$(cfg node-options ""); [ -n "$no" ] && export NODE_OPTIONS="$no"
  "$(cfg script-shell /bin/sh)" -c "$body"
}
echo "npm ${pos[*]} node=${STUB_NODE_RAN-?}" >>"$STUB_NODELOG"
case "${pos[0]-}" in
  ci) if [ "$(basename "$PWD")" = ui ]; then s=ci-ui; else s=ci-root; fi
      bash "$STUB_HOOK" "$s" || exit
      if [ "$(cfg ignore-scripts false)" != true ] && [ "$(script prepare)" != "{}" ]; then runscript prepare || exit; fi ;;
  test) runscript test ;;
  run) runscript "${pos[1]}" ;;
  pkg) [ -n "${STUB_PKG_FAIL:-}" ] && { echo "npm error pkg broke" >&2; exit 1; }
       script "${pos[2]#scripts.}" ;;
  *) echo "stub npm: ${pos[*]}?" >&2; exit 9 ;;
esac
EOF

# The stage hook: what each package.json script runs (as `node "$STUB_HOOK" <stage>`). It logs the stage to STUB_LOG and
# the node it ran under plus the `node` on its PATH to STUB_NODELOG, then: STUB_TAMPER edits a tracked file, STUB_RESTORE
# undoes that, STUB_MOVE checks out another commit, STUB_BACK returns to the first one, STUB_WIPE deletes the checkout,
# STUB_LOCK locks the worktree, STUB_SWAP renames the checkout and leaves a symlink to STUB_SWAP_TO in its place, STUB_FAIL fails (each a space-separated list of stage names). ci-root writes the checkout's file `a` to STUB_ENV.
cat >"$work/hook" <<'EOF'
s=$1
echo "$s" >>"$STUB_LOG"
echo "hook $s node=${STUB_NODE_RAN-?} path-node=$(node --version 2>/dev/null)" >>"$STUB_NODELOG"
[ "$s" = ci-root ] && echo "content=$(cat a)" >>"$STUB_ENV"
hit() { local x; for x in $1; do [ "$x" = "$s" ] && return 0; done; return 1; }
hit "${STUB_TAMPER:-}" && echo tampered >>a
hit "${STUB_RESTORE:-}" && git checkout -q -- a
hit "${STUB_MOVE:-}" && git checkout -q --detach HEAD~1
hit "${STUB_BACK:-}" && git checkout -q --detach -
hit "${STUB_WIPE:-}" && rm -rf "$PWD"
hit "${STUB_LOCK:-}" && git worktree lock "$PWD"
hit "${STUB_SWAP:-}" && { mv "$PWD" "$PWD.saved"; ln -s "$STUB_SWAP_TO" "$PWD"; }
hit "${STUB_MOVEIN:-}" && { mv "$PWD" "$PWD.saved"; mv "$STUB_MOVEIN_FROM" "$PWD"; }
hit "${STUB_FAIL:-}" && { echo "stub: $s failed" >&2; exit 3; }
echo "stub: $s ok"
EOF
printf 'exit 0\n' >"$work/exit0.js"   # stands for a module that calls process.exit(0)
mktc "$work/tc20" '${STUB_NODE:-v20.11.1}'     # the default toolchain (version settable per case)
mktc "$work/tc22" v22.3.0
mktc "$work/tcm20" v20.11.1                    # what the mise stub installs for node@20
mkdir -p "$work/bin-mise"
cat >"$work/bin-mise/mise" <<EOF
#!/usr/bin/env bash
# mise stub: \`mise x node@<v> -- cmd…\` runs cmd with that install's bin first on PATH; it knows node@20 only, and a bare
# "node" means the newest (v22).
echo "mise \$*" >>"\$STUB_MISE_LOG"
[ "\$1" = x ] && [ "\$3" = -- ] || exit 9
case "\$2" in node@20|node@20.11|node@20.11.1) d=$work/tcm20 ;; node) d=$work/tc22 ;; *) echo "mise: no \$2" >&2; exit 1 ;; esac
shift 3; PATH="\$d/bin:\$PATH" exec "\$@"
EOF
chmod +x "$work/bin-mise/mise"
P="$work/tc20/bin:/usr/bin:/bin"

mkrepo() {   # mkrepo <dir> [node-version value] [scripts]: two commits, this repo's ci.yml, a package.json, ui/
  local scripts=${3-lint typecheck test build} s json=
  for s in $scripts; do json+="${json:+,}\"$s\":\"node \\\"\$STUB_HOOK\\\" $s\""; done
  mkdir -p "$1/ui" "$1/.github/workflows" && git -C "$1" init -q &&
    sed -E "s|^([[:space:]]*node-version:).*|\1 ${2-20}|" "$realci" >"$1/.github/workflows/ci.yml" &&
    printf '{"name":"fixture","version":"1.0.0","scripts":{%s}}\n' "$json" >"$1/package.json" &&
    echo old >"$1/a" && echo '{"name":"ui","version":"1.0.0"}' >"$1/ui/package.json" && git -C "$1" add -A &&
    git -C "$1" -c user.name=t -c user.email=t@t commit -qm one &&
    echo x >"$1/a" && git -C "$1" -c user.name=t -c user.email=t@t commit -qam two
}
commit() { git -C "$1" add -A && git -C "$1" -c user.name=t -c user.email=t@t commit -qm "$2"; }
run() {   # run <repo> [args…]: gate with the stubs; sets out, rc. PATH and extra env come from RUNPATH / RUNENV
  local repo=$1; shift
  : >"$work/log"; : >"$work/env"; : >"$work/mise"; : >"$work/nodelog"
  out=$(cd "$repo" && env PATH="${RUNPATH:-$P}" HOME="$work/home" TMPDIR="$work/tmp" STUB_LOG="$work/log" \
        STUB_ENV="$work/env" STUB_MISE_LOG="$work/mise" STUB_NODELOG="$work/nodelog" STUB_HOOK="$work/hook" \
        ${RUNENV:-} bash "$gate" "$@" 2>&1 </dev/null); rc=$?
}
log() { tr '\n' ' ' <"$work/log"; }
ALL="ci-root ci-ui lint typecheck test build "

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
  [ "$rc" = 1 ] && [ "$(log)" = "$ALL" ] && grep -qx "local-gate $sha FAIL $s" <<<"$out" &&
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

# 4. Node: the version comes from ci.yml at the commit; any other on the runner is a FAIL before any stage
RUNENV="STUB_NODE=v22.3.0" run "$r"
[ "$rc" = 1 ] && [ -z "$(log)" ] && grep -qx "local-gate $sha FAIL node" <<<"$out" &&
  ok "node 22 where ci.yml says 20: FAIL node, nothing runs" || no "node 22 accepted (rc=$rc, ran '$(log)')" "$out"
r4=$work/r4; mkrepo "$r4" "'18'"
RUNENV="STUB_NODE=v18.20.0" run "$r4"
[ "$rc" = 0 ] && ok "the node major is read from ci.yml (18 there, 18 here: PASS)" || no "ci.yml node 18 (rc=$rc)" "$out"
# 4a. setup-node's version forms: a full version is that version, major.minor is that minor, 20.x is the major
r4b=$work/r4b; mkrepo "$r4b" "'20.19.0'"; run "$r4b"
[ "$rc" = 1 ] && [ -z "$(log)" ] && grep -q ' FAIL node$' <<<"$out" &&
  ok "ci.yml 20.19.0, node 20.11.1: FAIL node (not read as 20)" || no "20.19.0 vs 20.11.1 (rc=$rc, ran '$(log)')" "$out"
r4c=$work/r4c; mkrepo "$r4c" "'20.11'"; run "$r4c"
[ "$rc" = 0 ] && ok "ci.yml '20.11' (quoted), node 20.11.1: PASS" || no "'20.11' (rc=$rc)" "$out"
# 4c2. an UNQUOTED decimal with a minor part is a YAML number to GitHub (20.10 is 20.1): never read as text, exit 2
r4h=$work/r4h; mkrepo "$r4h" "20.10"; RUNENV="STUB_NODE=v20.10.2" run "$r4h"
[ "$rc" = 2 ] && [ -z "$(log)" ] && grep -q 'quote' <<<"$out" && ok "ci.yml unquoted 20.10: exit 2, nothing runs (YAML reads it as 20.1)" ||
  no "unquoted 20.10 (rc=$rc, ran '$(log)')" "$out"
r4i=$work/r4i; mkrepo "$r4i" "'20.10'"; RUNENV="STUB_NODE=v20.10.2" run "$r4i"
[ "$rc" = 0 ] && ok "ci.yml '20.10' (quoted), node 20.10.2: PASS, exact text" || no "quoted 20.10 (rc=$rc)" "$out"
RUNENV="STUB_NODE=v20.1.0" run "$r4i"
[ "$rc" = 1 ] && grep -q ' FAIL node$' <<<"$out" && ok "ci.yml '20.10', node 20.1.0: FAIL node" || no "'20.10' vs 20.1.0 (rc=$rc)" "$out"
r4j=$work/r4j; mkrepo "$r4j" 20; RUNENV="STUB_NODE=v20.11.1" run "$r4j"
[ "$rc" = 0 ] && ok "ci.yml unquoted integer 20 is still accepted" || no "unquoted 20 (rc=$rc)" "$out"
r4d=$work/r4d; mkrepo "$r4d" "20.x"; run "$r4d"
[ "$rc" = 0 ] && ok "ci.yml 20.x, node 20.11.1: PASS" || no "20.x (rc=$rc)" "$out"
r4e=$work/r4e; mkrepo "$r4e" "'lts/*'"; run "$r4e"
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "ci.yml lts/*: exit 2, nothing runs" || no "lts/* (rc=$rc)" "$out"
r5=$work/r5; mkrepo "$r5"; grep -v 'node-version:' "$r5/.github/workflows/ci.yml" >"$work/ci.tmp"
cp "$work/ci.tmp" "$r5/.github/workflows/ci.yml"; commit "$r5" nonode; run "$r5"
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "no node-version in ci.yml: exit 2, nothing runs" || no "no node-version (rc=$rc)" "$out"
# 4b. ci.yml must be the workflow the gate runs: a step added there is exit 2, never a PASS that skipped it
r4f=$work/r4f; mkrepo "$r4f" 20 "lint typecheck test build security"
printf '      - name: Security\n        run: npm run security\n' >>"$r4f/.github/workflows/ci.yml"; commit "$r4f" sec
RUNENV="STUB_FAIL=security" run "$r4f"
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "a ci.yml step the gate does not run: exit 2, nothing runs" || no "extra ci.yml step (rc=$rc, ran '$(log)')" "$out"
r4g=$work/r4g; mkrepo "$r4g"
sed 's/run: npm test/run: npm test -- --bail/' "$r4g/.github/workflows/ci.yml" >"$work/ci.tmp"
cp "$work/ci.tmp" "$r4g/.github/workflows/ci.yml"; commit "$r4g" bail; run "$r4g"
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "a changed ci.yml command: exit 2" || no "changed ci.yml command (rc=$rc)" "$out"
git -C "$r4g" checkout -q HEAD~1 -- .github; commit "$r4g" back
sed 's/name: Lint$/name: Lint the code  # renamed/' "$r4g/.github/workflows/ci.yml" >"$work/ci.tmp"
{ cat "$work/ci.tmp"; printf '# a comment\n\n'; } >"$r4g/.github/workflows/ci.yml"; commit "$r4g" names; run "$r4g"
[ "$rc" = 0 ] && ok "comments, blank lines and step names in ci.yml change nothing" || no "cosmetic ci.yml (rc=$rc)" "$out"

# 4c. with mise on PATH the node it selects for ci.yml's version runs npm (PATH's own node is 22). Not claimed: that a
# script's own `node` resolves to it (npm puts node_modules/.bin first; the stub does not model that)
RUNPATH="$work/bin-mise:$work/tc22/bin:/usr/bin:/bin" run "$r"
[ "$rc" = 0 ] && grep -q "^mise x node@20 -- " "$work/mise" && ! grep -v "node=v20.11.1" "$work/nodelog" | grep -q . &&
  ok "mise present: the checked node (mise's node@20) runs npm" || no "mise use (rc=$rc)" "$(cat "$work/mise" "$work/nodelog")"
# 4d. no mise: PATH's node 20 is checked, so npm must run under THAT node, not under an npm launcher bound to 22
mkdir -p "$work/mixed"; ln -sf "$work/tc20/bin/node" "$work/mixed/node"
printf '#!/usr/bin/env bash\nexec %s %s "$@"\n' "$work/tc22/bin/node" "$work/tc22/lib/node_modules/npm/bin/npm-cli.js" >"$work/mixed/npm"
chmod +x "$work/mixed/npm"
RUNPATH="$work/mixed:/usr/bin:/bin" RUNENV="STUB_FAIL=lint" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint" <<<"$out" && ! grep -v "node=v20.11.1" "$work/nodelog" | grep -q . &&
  ok "an npm launcher bound to another node is never used" || no "npm launcher (rc=$rc)" "$out$(cat "$work/nodelog")"
# 4e. a node with no npm beside it: exit 2, nothing runs (never some other npm from PATH)
mkdir -p "$work/bare/bin" "$work/bare-npm"; cp "$work/tc20/bin/node" "$work/bare/bin/node"; cp "$work/mixed/npm" "$work/bare-npm/npm"
RUNPATH="$work/bare/bin:$work/bare-npm:/usr/bin:/bin" run "$r"
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "no npm beside the checked node: exit 2, nothing runs" || no "bare node (rc=$rc, ran '$(log)')" "$out"

# 5. npm settings from the host never reach a stage: a failing lint must FAIL whatever the host's npm config says
RUNENV="NPM_CONFIG_SCRIPT_SHELL=/bin/true STUB_FAIL=lint" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint" <<<"$out" && ok "script-shell from the environment: lint still runs and fails" ||
  no "env script-shell (rc=$rc)" "$out"
printf 'script-shell=/bin/true\n' >"$work/home/.npmrc"; RUNENV="STUB_FAIL=lint" run "$r"; rm -f "$work/home/.npmrc"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint" <<<"$out" && ok "script-shell from the user npmrc: lint still runs and fails" ||
  no "user npmrc script-shell (rc=$rc)" "$out"
RUNENV="npm_config_node_options=--require=$work/exit0.js STUB_FAIL=lint" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint" <<<"$out" && ok "node-options from the environment never reach a script" ||
  no "env node-options (rc=$rc)" "$out"
printf 'node-options=--require=%s\n' "$work/exit0.js" >"$work/home/.npmrc"; RUNENV="STUB_FAIL=lint" run "$r"; rm -f "$work/home/.npmrc"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint" <<<"$out" && ok "node-options from the user npmrc never reach a script" ||
  no "user npmrc node-options (rc=$rc)" "$out"
mkdir -p "$work/tc20/etc"; printf 'node-options=--require=%s\n' "$work/exit0.js" >"$work/tc20/etc/npmrc"
RUNENV="STUB_FAIL=lint" run "$r"; rm -f "$work/tc20/etc/npmrc"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint" <<<"$out" && ok "node-options from the global npmrc never reach a script" ||
  no "global npmrc node-options (rc=$rc)" "$out"
r5b=$work/r5b; mkrepo "$r5b" 20 "lint typecheck test build prepare"
RUNENV="npm_config_ignore_scripts=true" run "$r5b"
[ "$rc" = 0 ] && grep -qx prepare "$work/log" && ok "ignore-scripts from the environment: install lifecycle scripts still run" ||
  no "ignore-scripts (rc=$rc, ran '$(log)')" "$out"
printf 'ignore-scripts=true\n' >"$r5b/.npmrc"; commit "$r5b" npmrc; run "$r5b"
[ "$rc" = 0 ] && grep -qx prepare "$work/log" && ok "ignore-scripts from the commit's .npmrc: install lifecycle scripts still run" ||
  no "project ignore-scripts (rc=$rc, ran '$(log)')" "$out"
r5d=$work/r5d; mkrepo "$r5d"; printf 'script-shell=/bin/true\n' >"$r5d/.npmrc"; commit "$r5d" npmrc
RUNENV="STUB_FAIL=lint" run "$r5d"
[ "$rc" = 1 ] && grep -qx "local-gate $(git -C "$r5d" rev-parse HEAD) FAIL lint" <<<"$out" &&
  ok "script-shell from the commit's .npmrc: scripts still run under /bin/sh" || no "project script-shell (rc=$rc)" "$out"
# 5e. host node environment never reaches node or npm. REAL node (a copy of the host's, if any) runs a tiny npm-cli.js:
# ci exits 0, `run lint` exits 1. A NODE_OPTIONS preload that exits 0 for npm-cli.js would turn that red into a PASS.
realnode=$(command -v node 2>/dev/null)
if [ -n "$realnode" ] && "$realnode" -p 1 >/dev/null 2>&1; then
  rv=$("$realnode" --version); rmaj=${rv#v}; rmaj=${rmaj%%.*}
  mkdir -p "$work/rtc/bin" "$work/rtc/lib/node_modules/npm/bin"; cp "$(readlink -f "$realnode")" "$work/rtc/bin/node"
  cat >"$work/rtc/lib/node_modules/npm/bin/npm-cli.js" <<'EOF'
const a = process.argv.slice(2).filter((x) => !x.startsWith('--'));
if (a[0] === 'pkg') { console.log(JSON.stringify('x')); process.exit(0); }
if (a[0] === 'run' && a[1] === 'lint') process.exit(1);
process.exit(0);
EOF
  cat >"$work/preload.cjs" <<'EOF'
if (process.argv[1] && process.argv[1].endsWith('/npm-cli.js') && ['ci', 'run', 'test'].some((c) => process.argv.includes(c))) process.exit(0);
EOF
  r5e=$work/r5e; mkrepo "$r5e" "$rmaj"
  RUNPATH="$work/rtc/bin:/usr/bin:/bin" run "$r5e"
  [ "$rc" = 1 ] && grep -qx "local-gate $(git -C "$r5e" rev-parse HEAD) FAIL lint" <<<"$out" &&
    ok "real node: the gate's own run is red on a failing lint (control: no host env)" || no "real node control (rc=$rc)" "$out"
  RUNPATH="$work/rtc/bin:/usr/bin:/bin" RUNENV="NODE_OPTIONS=--require=$work/preload.cjs" run "$r5e"
  [ "$rc" = 1 ] && grep -qx "local-gate $(git -C "$r5e" rev-parse HEAD) FAIL lint" <<<"$out" &&
    ok "real node: a host NODE_OPTIONS preload that exits 0 cannot fake a PASS" || no "NODE_OPTIONS preload (rc=$rc)" "$out"
  # the stub-node view of the rule: no NODE_* from the host reaches a stage (NODE_EXTRA_CA_CERTS only adds trust: kept)
  printf 'echo "env NODE_ENV=${NODE_ENV-} NODE_PATH=${NODE_PATH-} NODE_OPTIONS=${NODE_OPTIONS-} CA=${NODE_EXTRA_CA_CERTS-}" >>"$STUB_NODELOG"\n' >>"$work/hook"
  RUNENV="NODE_ENV=production NODE_PATH=/x/p NODE_OPTIONS=--max-old-space-size=1 NODE_EXTRA_CA_CERTS=/x/ca.pem" run "$r"
  [ "$(grep '^env ' "$work/nodelog" | sort -u)" = "env NODE_ENV= NODE_PATH= NODE_OPTIONS= CA=/x/ca.pem" ] &&
    ok "NODE_* is dropped before every stage; NODE_EXTRA_CA_CERTS (trust only) is kept" || no "NODE_* env" "$(cat "$work/nodelog")"
else
  echo "skip real-node cases: no node on PATH"
fi
# 5b. a script package.json does not define is a red, never a skip; a package query that fails is a red too
r5c=$work/r5c; mkrepo "$r5c" 20 "lint test build"; printf 'if-present=true\n' >"$r5c/.npmrc"; commit "$r5c" npmrc
RUNENV="npm_config_if_present=true" run "$r5c"
[ "$rc" = 1 ] && grep -qx "local-gate $(git -C "$r5c" rev-parse HEAD) FAIL typecheck" <<<"$out" && ! grep -qx typecheck "$work/log" &&
  grep -qx build "$work/log" && ok "a missing script is a red stage (not run, later stages run)" ||
  no "missing script (rc=$rc, ran '$(log)')" "$out"
RUNENV="STUB_PKG_FAIL=1" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL lint typecheck test build" <<<"$out" && [ "$(log)" = "ci-root ci-ui " ] &&
  ok "a failing package query is a red stage, never a run" || no "pkg query failure (rc=$rc, ran '$(log)')" "$out"

# 6. the run uses a clean checkout of the commit: a dirty main tree changes nothing and is left as it was
echo y >"$r/a"; echo z >"$r/stray.ts"; run "$r"
[ "$rc" = 0 ] && grep -q "^content=x$" "$work/env" && grep -qx "local-gate $sha PASS" <<<"$out" &&
  ok "a dirty main tree: the stages see the commit's files" || no "dirty main tree (rc=$rc)" "$out$(cat "$work/env")"
[ "$(cat "$r/a")" = y ] && [ -f "$r/stray.ts" ] && ok "the main tree is left untouched" || no "main tree changed"
git -C "$r" checkout -q -- a; rm -f "$r/stray.ts"
# 6b. a commit argument gates that commit
old=$(git -C "$r" rev-parse HEAD~1); run "$r" HEAD~1
[ "$rc" = 0 ] && grep -qx "local-gate $old PASS" <<<"$out" && grep -q "^content=old$" "$work/env" &&
  ok "a commit argument gates that commit" || no "commit argument (rc=$rc)" "$out"
run "$r" no-such-rev
[ "$rc" = 2 ] && [ -z "$(log)" ] && ok "an unknown commit: exit 2" || no "unknown commit (rc=$rc)" "$out"
# 6c. the checkout must still be the commit, tracked files unchanged, after EVERY stage (not only at the end)
RUNENV="STUB_TAMPER=lint" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL checkout-changed" <<<"$out" && ok "a tracked file edited mid-run: FAIL" ||
  no "tamper (rc=$rc)" "$out"
RUNENV="STUB_MOVE=test" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL checkout-changed" <<<"$out" && ok "another commit checked out mid-run: FAIL" ||
  no "move (rc=$rc)" "$out"
RUNENV="STUB_TAMPER=lint STUB_RESTORE=build" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL checkout-changed" <<<"$out" && [ "$(log)" = "ci-root ci-ui lint " ] &&
  ok "an edit one stage makes and a later one undoes: FAIL, stopped at the stage that made it" || no "edit then restore (rc=$rc, ran '$(log)')" "$out"
RUNENV="STUB_MOVE=typecheck STUB_BACK=build" run "$r"
[ "$rc" = 1 ] && grep -qx "local-gate $sha FAIL checkout-changed" <<<"$out" && [ "$(log)" = "ci-root ci-ui lint typecheck " ] &&
  ok "a checkout one stage moves and a later one moves back: FAIL" || no "move then back (rc=$rc, ran '$(log)')" "$out"
# 6d. nothing is left behind: no worktree registered, no temp dir
[ "$(git -C "$r" worktree list | wc -l)" = 1 ] && [ -z "$(ls -A "$work/tmp")" ] && ok "the checkout is removed after each run" ||
  no "leftovers: $(git -C "$r" worktree list) / $(ls -A "$work/tmp")"
RUNENV="STUB_WIPE=build" run "$r"
[ "$rc" = 1 ] && [ "$(git -C "$r" worktree list | wc -l)" = 1 ] && [ -z "$(ls -A "$work/tmp")" ] &&
  ok "a stage that deletes the checkout: FAIL, and this run's registration is still removed" ||
  no "wiped checkout (rc=$rc): $(git -C "$r" worktree list)" "$out"
RUNENV="STUB_LOCK=build" run "$r"
[ "$rc" = 0 ] && [ "$(git -C "$r" worktree list | wc -l)" = 1 ] && [ -z "$(ls -A "$work/tmp")" ] &&
  ok "a stage that locks the checkout: it is still removed" || no "locked checkout left (rc=$rc): $(git -C "$r" worktree list)" "$out"
# 6e. cleanup touches only this run's own worktree: another (stale) registration of the repo survives, also when the
# checkout cannot be made
rw=$work/rw; mkrepo "$rw"; git -C "$rw" worktree add -q --detach "$work/other" HEAD; rm -rf "$work/other"
run "$rw"
[ "$rc" = 0 ] && git -C "$rw" worktree list --porcelain | grep -qx "worktree $work/other" &&
  ok "another worktree's stale registration is left alone" || no "other worktree pruned (rc=$rc)" "$(git -C "$rw" worktree list)"
mkdir -p "$work/bin-gitfail"
printf '#!/usr/bin/env bash\ncase " $* " in *" worktree add "*) echo "git: no" >&2; exit 128 ;; esac\nexec /usr/bin/git "$@"\n' >"$work/bin-gitfail/git"
chmod +x "$work/bin-gitfail/git"
RUNPATH="$work/bin-gitfail:$P" run "$rw"
[ "$rc" = 2 ] && [ -z "$(log)" ] && git -C "$rw" worktree list --porcelain | grep -qx "worktree $work/other" && [ -z "$(ls -A "$work/tmp")" ] &&
  ok "a checkout that cannot be made: exit 2, nothing runs, no one else's worktree touched" ||
  no "worktree add failure (rc=$rc)" "$out$(git -C "$rw" worktree list)"

# 6f. a stage that renames this run's checkout and leaves a symlink to ANOTHER registered worktree in its place: cleanup
# must not remove that worktree (directory or registration), and still leaves nothing of its own
rs=$work/rs; mkrepo "$rs"; git -C "$rs" worktree add -q --detach "$work/otherwt" HEAD; echo keep >"$work/otherwt/keep"
RUNENV="STUB_SWAP=build STUB_SWAP_TO=$work/otherwt" run "$rs"
[ -f "$work/otherwt/keep" ] && git -C "$rs" worktree list --porcelain | grep -qx "worktree $work/otherwt" &&
  ok "a swapped-in symlink to another worktree: that worktree and its registration survive" ||
  no "other worktree removed (rc=$rc): $(git -C "$rs" worktree list)" "$out"
[ "$(git -C "$rs" worktree list | wc -l)" = 2 ] && [ -z "$(ls -A "$work/tmp")" ] &&
  ok "...and this run's own registration and temp dir are still gone" || no "leftovers after swap: $(git -C "$rs" worktree list) / $(ls -A "$work/tmp")"
# ...and the gate itself declined the path (git 2.43 also refuses it, "does not point back", so the end state alone
# cannot tell a gate that asked git to remove the swapped path from one that did not; its own line can)
grep -q "is no longer the checkout this run made" <<<"$out" &&
  ok "...the gate declined to remove the swapped path by name" || no "gate did not decline the swapped path" "$out"
git -C "$rs" worktree remove -f -f "$work/otherwt" 2>/dev/null; rm -rf "$work/otherwt"

# 6h. a stage that renames this run's checkout and MOVES another worktree's directory (not a symlink) into its place
# (xreview #6 r4): FAIL checkout-changed, and cleanup deletes nothing it did not make: the moved-in directory and its
# file survive (the temp dir is kept, with a line saying so); this run's own checkout and registration are gone
rm2=$work/rm2; mkrepo "$rm2"; git -C "$rm2" worktree add -q --detach "$work/movein" HEAD; echo keep >"$work/movein/keep"
RUNENV="STUB_MOVEIN=build STUB_MOVEIN_FROM=$work/movein" run "$rm2"
left=$(ls -d "$work"/tmp/local-gate.*/src 2>/dev/null | head -n 1)
[ "$rc" = 1 ] && grep -q "FAIL checkout-changed" <<<"$out" &&
  ok "a checkout replaced by another directory: FAIL checkout-changed" || no "moved-in directory (rc=$rc)" "$out"
[ -n "$left" ] && [ -f "$left/keep" ] && grep -q "holds something this run did not make" <<<"$out" &&
  ok "...the moved-in directory and its file survive cleanup, the temp dir is kept with a line" ||
  no "moved-in directory deleted by cleanup" "$out"
[ -n "$left" ] && ! ls -d "$work"/tmp/local-gate.*/src.saved >/dev/null 2>&1 &&
  ! git -C "$rm2" worktree list --porcelain | grep -qxF "worktree $left" &&
  ok "...and this run's own checkout (renamed) and registration are gone" ||
  no "own checkout left: $(ls -A "${left%/src}" 2>/dev/null) / $(git -C "$rm2" worktree list)" "$out"
[ -n "$left" ] && rm -rf "${left%/src}"
git -C "$rm2" worktree prune 2>/dev/null

# 6g. cleanup leaves the checkout before removing it: a /bin/sh program first on PATH (an rm stand-in, as some agent
# harnesses install) must not start in a deleted directory ("sh: 0: getcwd() failed" in the gate's output)
mkdir -p "$work/bin-shrm"; printf '#!/bin/sh\nexec /bin/rm "$@"\n' >"$work/bin-shrm/rm"; chmod +x "$work/bin-shrm/rm"
RUNPATH="$work/bin-shrm:$P" run "$r"
[ "$rc" = 0 ] && ! grep -q getcwd <<<"$out" && [ -z "$(ls -A "$work/tmp")" ] &&
  ok "a /bin/sh rm first on PATH: no getcwd error, nothing left" || no "getcwd error or leftovers (rc=$rc)" "$out"

# 7. usage
run "$r" --bogus
[ "$rc" = 2 ] && grep -q "^usage: local-gate.sh" <<<"$out" && ok "a dash argument is a usage error (exit 2), never handed to git" ||
  no "unknown option (rc=$rc)" "$out"
run "$r" HEAD HEAD
[ "$rc" = 2 ] && ok "two commits exit 2" || no "two commits (rc=$rc)" "$out"
run "$r" --known-red typecheck
[ "$rc" = 2 ] && ok "--known-red is gone (exit 2): a red on main is a maintainer's call, not a flag" || no "--known-red accepted (rc=$rc)" "$out"

echo "local-gate tests: $pass pass, $fail fail"
[ "$fail" = 0 ]
