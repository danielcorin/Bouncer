#!/usr/bin/env bash
# The single deterministic merge gate for an app built on Packages/AppAutomation. Any command failure fails the check.
# Run it through the app's wrapper, `scripts/verify.sh` (or with MACAPP_ROOT set to the app's folder).
#
# Each step prints one `VERIFY <step> PASS (Ns)` or `VERIFY <step> FAIL (exit N, Ns)` line with the seconds it took,
# after its own output, and the run ends with `VERIFY RESULT PASS (Ns)` or `VERIFY RESULT FAIL at <step> (Ns)`. Watch
# for those rather than for "error" or "failed": compiler warnings and xcodebuild's own chatter contain both words on
# runs that pass. Steps run at once wherever one doesn't need another's output (the checks beside the builds, the
# iPhone build beside the Mac one, the probes and the fixture beside the unit tests), so they finish, and print, in the order they
# end; the first to fail ends the run and stops the rest. A step's seconds are its own; the result's are the wall clock.
#
# While iterating, run part of it: `--only lint,generated` runs just those steps, `--from scenarios` that step and
# every one after it in the list `--help` prints (later steps use earlier ones' output: the project from xcodegen,
# the builds, so `--from` suits a tree where the earlier steps already ran). A partial run ends with
# `VERIFY RESULT PARTIAL PASS`, never `VERIFY RESULT PASS`: hand off only after the whole gate has passed.
#
# `--scope auto` skips the slower steps the change can't affect (tools/automation/gate-scope.py decides from the
# project's targets; a skipped step prints `VERIFY <step> SKIP (scope: ...)`). The change is what `git diff HEAD` and
# the untracked files show in the app's repository, plus VERIFY_SHARED_CHANGES (the shared tools/ and Packages/ files
# changed, one per line) or, when that isn't set, what git shows for them in the monorepo. Without git it runs every
# step. It rests on HEAD having passed every step, which the nightly full run checks.
#
# The steps an app doesn't have are left out: `compatibility` needs scripts/check-compatibility.py, `lint` a
# .swiftlint.yml, `app-icon` an icon script with a --check mode, `grammars-package` Packages/Grammars, `signing`
# scripts/check-signing.py, `iphone-build` Sources/Mobile. app.conf may set VERIFY_TEST_WORKERS=N to run the unit
# tests in N processes at once (see mac_tests).
#
# `--chat [<id>]` gates HEAD plus only that chat's own lines (by default $AGENTS_CHAT_ID's) in a private copy, and
# records the pass for `agents chat commit`: the gate for a folder other chats are editing too. `--paths`, `--head`,
# `--isolated`, `--cold`, and `--full` also run in the private copy; verify-isolated.sh --help says more.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# The private copy's options go to verify-isolated.sh, which runs this script again inside the copy. Every app gets
# them this way; only Agents had them, so three chats sharing a Space's worktree in Demo could never record a pass and
# committed whole files with plain git (2026-12-11).
for argument in "$@"; do
  case "$argument" in
    --chat|--paths|--head|--isolated|--cold|--full|--allow-unknown) exec "$SCRIPT_DIR/verify-isolated.sh" "$@" ;;
  esac
done
# shellcheck source=../lib/macapp.sh
source "$SCRIPT_DIR/../lib/macapp.sh"
macapp_resolve_root
export MACAPP_ROOT="$APP_ROOT"
cd "$APP_ROOT"
app="$(python3 -c 'import json; print(json.load(open("API/generation.json"))["coreModule"].removesuffix("Core"))')"
http="$(python3 -c 'import json; print("1" if json.load(open("API/generation.json")).get("http") else "")')"
project="$app.xcodeproj"

has() {
  case "$1" in
    compatibility) [[ -f scripts/check-compatibility.py ]] ;;
    lint) [[ -f .swiftlint.yml ]] ;;
    app-icon) grep -q -- '--check' scripts/generate-app-icon.swift 2>/dev/null ;;
    grammars-package) [[ -d Packages/Grammars ]] ;;
    signing) [[ -f scripts/check-signing.py ]] ;;
    iphone-build) [[ -d Sources/Mobile ]] ;;
    *) return 0 ;;
  esac
}
steps=()
for name in compatibility generated lint app-icon dependencies target-sources ui-boundary verification-fixtures generator automation-package grammars-package \
            xcodegen signing mac-build-and-tests compiler-boundary automation-fixture-build automation scenarios iphone-build no-coverage; do
  if has "$name"; then steps+=("$name"); fi
done
only=""
from=""
scope=all
while (($#)); do
  case "$1" in
    --only) only=",${2:?--only takes step names, comma-separated},"; shift 2 ;;
    --from) from="${2:?--from takes a step name}"; shift 2 ;;
    --scope) scope="${2:?--scope takes auto or all}"; shift 2
             [[ "$scope" == auto || "$scope" == all ]] || { echo "--scope takes auto or all" >&2; exit 2; } ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; echo "Steps: ${steps[*]}"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
for name in ${only//,/ } $from; do
  [[ " ${steps[*]} " == *" $name "* ]] || { echo "unknown step: $name (steps: ${steps[*]})" >&2; exit 2; }
done
partial=$([[ -n "$only$from" ]] && echo 1 || echo 0)
test_workers="${VERIFY_TEST_WORKERS:-}"

# The steps --only or --from chose, in the list's order.
chosen=" "
reached=$([[ -z "$from" ]] && echo 1 || echo 0)
for name in "${steps[@]}"; do
  [[ "$name" == "$from" ]] && reached=1
  if [[ -n "$only" ]]; then
    [[ "$only" == *",$name,"* ]] && chosen+="$name "
  elif ((reached)); then
    chosen+="$name "
  fi
done
is_chosen() { [[ "$chosen" == *" $1 "* ]]; }

# --scope auto: what gate-scope.py says the change reaches. `scoped` lists the conditional steps that run, `skipped`
# the chosen ones it leaves out.
scoped="" scope_why="" skipped=""
if [[ "$scope" == auto ]]; then
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && [[ "$(git rev-parse --show-toplevel)" == "$(pwd -P)" ]]; then
    changes="$( { git --no-optional-locks diff --name-only --no-renames HEAD; git --no-optional-locks ls-files --others --exclude-standard; } |
      grep -vx '.verify-owner' | sed 's/^/app /' || true)"
    if [[ -n "${VERIFY_SHARED_CHANGES+set}" ]]; then
      shared="$VERIFY_SHARED_CHANGES"
    elif git -C "$MONOREPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      shared="$( { git -C "$MONOREPO_ROOT" --no-optional-locks diff --name-only --no-renames HEAD -- tools Packages;
                   git -C "$MONOREPO_ROOT" --no-optional-locks ls-files --others --exclude-standard -- tools Packages; } || true)"
    else
      shared="tools/automation/unknown"
    fi
    changes+=$'\n'"$(sed '/^$/d; s/^/shared /' <<<"$shared")"
    answer="$(python3 "$SCRIPT_DIR/gate-scope.py" <<<"$changes")"
    scoped=" $(sed -n 's/^run //p' <<<"$answer" | tr '\n' ' ')"
    scope_why="$(sed -n 's/^why //p' <<<"$answer")"
  else
    scope="all"
    echo "VERIFY SCOPE all: the app isn't the top of a git checkout, so every step runs"
  fi
fi

# Run inside an Agents chat ($AGENTS_CHAT_ID), a whole gate that passes on a working tree holding only that chat's
# changes records the pass, so `agents chat commit` lands them without --unverified (three chats in two apps had
# committed with --unverified, 2026-12-10). Not inside verify-isolated.sh's copy (VERIFY_IN_COPY), which records the
# pass of the candidate it built itself. The working tree is read as a tree through a scratch index, before the steps
# and again after: a change during the run records nothing.
chat_record=0 chat_tree="" chat_head=""
worktree_tree() {
  local index
  index="$(mktemp "${TMPDIR:-/tmp}/verify-index.XXXXXX")"
  cp "$(git rev-parse --git-path index)" "$index" 2>/dev/null || true
  GIT_INDEX_FILE="$index" git --no-optional-locks add -A >/dev/null 2>&1 && GIT_INDEX_FILE="$index" git write-tree
  rm -f "$index"
}
if [[ -n "${AGENTS_CHAT_ID:-}" ]] && ((partial == 0)) && [[ -z "${VERIFY_IN_COPY:-}" ]] && command -v agents >/dev/null &&
   git rev-parse --is-inside-work-tree >/dev/null 2>&1 && [[ "$(git rev-parse --show-toplevel)" == "$(pwd -P)" ]]; then
  chat_tree="$(worktree_tree || true)" chat_head="$(git rev-parse HEAD 2>/dev/null || true)"
  [[ -z "$chat_tree" || -z "$chat_head" ]] || chat_record=1
fi
record_chat_pass() {
  ((chat_record)) || return 0
  local candidate tree base checkout
  if [[ "$(worktree_tree || true)" != "$chat_tree" || "$(git rev-parse HEAD)" != "$chat_head" ]]; then
    echo "VERIFY CANDIDATE not recorded: the working tree or HEAD changed during the run; scripts/verify.sh --chat gates" \
         "only this chat's lines in a private copy, so other chats' edits can't change it mid-run"
    return 0
  fi
  candidate="$(agents chat candidate "$AGENTS_CHAT_ID" --json 2>/dev/null)" || {
    echo "VERIFY CANDIDATE not recorded: agents chat candidate failed (is this the chat's own checkout?)"; return 0; }
  IFS=$'\t' read -r tree base checkout < <(python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]
print(d["tree"], d["baseCommit"], d.get("checkout", ""), sep="\t")' <<<"$candidate") || true
  if [[ -n "$checkout" && "$(cd "$checkout" 2>/dev/null && pwd -P)" != "$(pwd -P)" ]]; then
    echo "VERIFY CANDIDATE not recorded: this chat's checkout is $checkout, not this app"
  elif [[ "$tree" == "$chat_tree" && "$base" == "$chat_head" ]]; then
    agents chat verified "$AGENTS_CHAT_ID" --tree "$tree" --base "$base" >/dev/null &&
      echo "VERIFY CANDIDATE $tree passed; agents chat commit can land it"
  else
    echo "VERIFY CANDIDATE not recorded: the working tree holds changes that aren't this chat's (agents chat diff" \
         "\"\$AGENTS_CHAT_ID\" --all true shows whose); scripts/verify.sh --chat gates only this chat's lines in a" \
         "private copy and records that pass for agents chat commit"
  fi
}

in_scope() {
  [[ "$scope" == all ]] && return 0
  case "$1" in
    compatibility|lint|app-icon|dependencies|target-sources|ui-boundary|xcodegen|signing) return 0 ;;
    mac-build-and-tests) [[ "$scoped" == *" mac-tests "* ]] ;;
    no-coverage) [[ "$scoped" == *" mac-build "* ]] ;;
    *) [[ "$scoped" == *" $1 "* ]] ;;
  esac
}

# xcodebuild -quiet prints "error: the following command failed with exit code 0 but produced no further output"
# for build phases that succeeded, and, when tests run in parallel, a line for every test class that started and
# every test that passed (hundreds, which would push a failure out of the last lines a failed run shows). Drop just
# those; pipefail keeps xcodebuild's own exit status.
xcode_flags=(-onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO)
drop_noise() {
  grep -v -e 'failed with exit code 0 but produced no further output' \
    -e "^Test case '.*' passed on '" -e "^Test suite '.*' started on '" || true
}
xcode() {
  xcodebuild -quiet -project "$project" -derivedDataPath "$@" "${xcode_flags[@]}" 2>&1 | drop_noise
}

# The Mac app and everything its scheme builds, the unit tests' bundle too when they're going to run: `mac-build`, a
# job of its own that the probes, the fixture, and the tests wait for.
mac_build() {
  local actions=(build)
  if is_chosen mac-build-and-tests && in_scope mac-build-and-tests; then actions+=(build-for-testing); fi
  xcode build -scheme "$app" -destination 'platform=macOS' "${actions[@]}"
}
# With VERIFY_TEST_WORKERS set, the unit tests run in that many processes at once, a test class in one process at a
# time: a test may share state with its own class's tests, never with another class's (a fixed path, port, or launchd
# label would collide), so an app opts in once its tests hold to that. Run that way, xcodebuild names the tests that
# failed without what they asserted, so a failed run ends with each failure's message and place, read from the
# result bundle this run wrote.
mac_tests() {
  local started code=0 bundle parallel=()
  [[ -z "$test_workers" ]] || parallel=(-parallel-testing-enabled YES -parallel-testing-worker-count "$test_workers")
  started="$(mktemp "${TMPDIR:-/tmp}/verify-tests-started.XXXXXX")"
  xcode build -scheme "$app" -destination 'platform=macOS' ${parallel[@]+"${parallel[@]}"} test-without-building || code=$?
  bundle="$(find build/Logs/Test -maxdepth 1 -name '*.xcresult' -newer "$started" 2>/dev/null | sort | tail -1)"
  if ((code)); then
    [[ -z "$bundle" ]] || python3 "$SCRIPT_DIR/test-failures.py" "$bundle" || true
  else
    # A pass names what ran: the counts, the bundle, and whether the classes in changed test files ran.
    [[ -z "$bundle" ]] || python3 "$SCRIPT_DIR/test-summary.py" "$bundle" || true
  fi
  rm -f "$started"
  return "$code"
}
# Its own derived data (build-ios), so it shares nothing with the Mac builds but the generated project. For the
# Simulator unless app.conf's IPHONE_BUILD_DESTINATION names a device build (unsigned, so it needs no account).
iphone_build() {
  xcodebuild -quiet -project "$project" -derivedDataPath build-ios -scheme "${app}Mobile" \
    -destination "${IPHONE_BUILD_DESTINATION:-generic/platform=iOS Simulator}" "${xcode_flags[@]}" build 2>&1 | drop_noise
}
# The wire fingerprint against ServerProtocol.version and the migration list against HEAD's (a second, with its
# fixture tests): a change that needs a protocol bump or renumbered migration fails before anything builds.
# (An app without those scripts skips the step.)
compatibility() { python3 scripts/check-compatibility.py && python3 scripts/test-compatibility.py; }
# The shared packages' own tests; the HTTP listener's only for an app that serves HTTP.
automation_package() {
  swift test --package-path "$MONOREPO_ROOT/Packages/AppAutomation" || return
  [[ -z "$http" ]] || swift test --package-path "$MONOREPO_ROOT/Packages/AppAutomationHTTP"
}
# The app's own sources, then the shared packages (their rule set is Packages/.swiftlint.yml), with the app's SwiftLint.
lint() {
  mise exec -- swiftlint lint --strict --quiet || return
  mise exec -- bash -c 'cd "$1" && swiftlint lint --strict --quiet' _ "$MONOREPO_ROOT/Packages"
}
run_step() {
  case "$1" in
    compatibility) compatibility ;;
    generated) "$SCRIPT_DIR/generate-api.sh" --check ;;
    lint) lint ;;
    app-icon) swift scripts/generate-app-icon.swift --check ;;
    dependencies) python3 "$SCRIPT_DIR/check-dependencies.py" ;;
    target-sources) python3 "$SCRIPT_DIR/check-target-sources.py" ;;
    ui-boundary) python3 "$SCRIPT_DIR/check-ui-boundary.py" ;;
    verification-fixtures) python3 "$SCRIPT_DIR/test-verification.py" ;;
    generator) python3 "$SCRIPT_DIR/test-generator.py" ;;
    automation-package) automation_package ;;
    grammars-package) swift test --package-path Packages/Grammars ;;
    xcodegen) mise exec -- xcodegen generate ;;
    signing) python3 scripts/check-signing.py ;;
    mac-build) mac_build ;;
    mac-build-and-tests) mac_tests ;;
    compiler-boundary) python3 "$SCRIPT_DIR/test-compiler-boundary.py" ;;
    automation-fixture-build) xcode build -scheme "${app}AutomationFixture" -destination 'platform=macOS' build ;;
    automation) python3 scripts/test-automation.py ;;
    scenarios) python3 "$SCRIPT_DIR/test-scenarios.py" ;;
    iphone-build) iphone_build ;;
    no-coverage) "$TOOLS_DIR/verify-no-coverage.sh" "build/Build/Products/Debug/$app.app" ;;
  esac
}
# What each step needs finished first. The Mac builds share one derived-data folder (build), so the fixture's build
# waits for the app's and the tests wait for the fixture's: two xcodebuilds on one folder contend for its build
# database. `generator` runs the generator `generated` builds, and `automation-package` builds the same package
# (SwiftPM would only wait for the other's lock).
needs() {
  case "$1" in
    signing|mac-build|iphone-build) echo xcodegen ;;
    generator|automation-package) echo generated ;;
    compiler-boundary|automation-fixture-build|no-coverage) echo mac-build ;;
    mac-build-and-tests) echo mac-build automation-fixture-build ;;
    automation) echo mac-build automation-fixture-build ;;
    # After the unit tests, not beside them: Agents' media scenario never reached "playing" while its unit tests
    # played audio in other processes (2026-12-03), and passed alone.
    scenarios) echo mac-build automation-fixture-build automation mac-build-and-tests ;;
  esac
}

# The jobs: every chosen step the scope keeps, plus `mac-build` when anything built from it runs.
jobs=() states=() pids=() logs=() began=()
add_job() { jobs+=("$1"); states+=(waiting); pids+=(""); logs+=(""); began+=(0); }
for name in "${steps[@]}"; do
  is_chosen "$name" || continue
  if ! in_scope "$name"; then
    skipped+="$name "
    echo "VERIFY $name SKIP (scope: $scope_why)"
    continue
  fi
  if [[ "$name" == mac-build-and-tests ]] || { [[ "$name" == no-coverage ]] && is_chosen mac-build-and-tests; }; then
    [[ " ${jobs[*]-} " == *" mac-build "* ]] || add_job mac-build
  fi
  add_job "$name"
done
# A scoped Mac build without its tests: the build still runs, as its own job.
if is_chosen mac-build-and-tests && [[ "$scope" == auto && "$scoped" == *" mac-build "* ]] && [[ " ${jobs[*]-} " != *" mac-build "* ]]; then
  add_job mac-build
fi

state_of() {
  local i
  for i in "${!jobs[@]}"; do [[ "${jobs[$i]}" == "$1" ]] && { echo "${states[$i]}"; return; }; done
  echo absent
}
ready() {
  local dep state
  for dep in $(needs "$1"); do
    state="$(state_of "$dep")"
    [[ "$state" == passed || "$state" == absent ]] || return 1
  done
}
stop_jobs() {
  local i
  for i in "${!jobs[@]}"; do
    if [[ "${states[$i]}" == running ]]; then pkill -TERM -P "${pids[$i]}" 2>/dev/null || true; kill "${pids[$i]}" 2>/dev/null || true; fi
    [[ -z "${logs[$i]}" ]] || rm -f "${logs[$i]}" "${logs[$i]}.code"
  done
}
trap stop_jobs EXIT
trap 'exit 130' INT TERM

# Start each job once what it needs has passed; print each as it ends, its output then its line.
while :; do
  pending=0
  for i in "${!jobs[@]}"; do
    case "${states[$i]}" in
      waiting)
        pending=1
        if ready "${jobs[$i]}"; then
          logs[i]="$(mktemp "${TMPDIR:-/tmp}/verify-step.XXXXXX")"
          began[i]=$SECONDS
          ( set +e; run_step "${jobs[$i]}" > "${logs[$i]}" 2>&1; echo $? > "${logs[$i]}.code" ) &
          pids[i]=$!
          states[i]=running
        fi ;;
      running)
        pending=1
        [[ -s "${logs[$i]}.code" ]] || continue
        wait "${pids[$i]}" 2>/dev/null || true
        code="$(cat "${logs[$i]}.code")"
        took=$((SECONDS - began[i]))
        cat "${logs[$i]}"
        rm -f "${logs[$i]}" "${logs[$i]}.code"
        logs[i]=""
        if ((code)); then
          states[i]=failed
          echo "VERIFY ${jobs[$i]} FAIL (exit $code, ${took}s)"
          echo "VERIFY RESULT FAIL at ${jobs[$i]} (${SECONDS}s)"
          exit "$code"
        fi
        states[i]=passed
        echo "VERIFY ${jobs[$i]} PASS (${took}s)" ;;
    esac
  done
  ((pending)) || break
  sleep 0.2
done

if ((partial)); then
  echo "VERIFY RESULT PARTIAL PASS (${only:+only ${only:1:${#only}-2}}${from:+from $from}, ${SECONDS}s): run the whole gate before handing off."
  exit 0
fi
echo "PASS: generated sources, UI boundaries, operation coverage, transport scenarios, and platform builds."
record_chat_pass || echo "VERIFY CANDIDATE not recorded: agents chat verified failed"
if [[ -n "$skipped" ]]; then
  echo "VERIFY RESULT PASS (${SECONDS}s; scoped, skipped: ${skipped% })"
else
  echo "VERIFY RESULT PASS (${SECONDS}s)"
fi
