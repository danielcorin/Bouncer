#!/usr/bin/env bash
# The single deterministic merge gate for an app built on Packages/AppAutomation. Any command failure fails the check.
# Run it through the app's wrapper, `scripts/verify.sh` (or with MACAPP_ROOT set to the app's folder).
#
# Each step prints one `VERIFY <step> PASS (Ns)` or `VERIFY <step> FAIL (exit N, Ns)` line with the seconds it took,
# and the run ends with `VERIFY RESULT PASS (Ns)` or `VERIFY RESULT FAIL at <step> (Ns)`. Watch for those rather than
# for "error" or "failed": compiler warnings and xcodebuild's own chatter contain both words on runs that pass.
# `iphone-build` runs beside the steps after the Mac build, so its seconds are the build's own, start to finish, and
# overlap theirs; the result's seconds are the wall clock.
#
# While iterating, run part of it: `--only lint,generated` runs just those steps, `--from scenarios` that step and
# every one after it (later steps use earlier ones' output: the project from xcodegen, the builds, so `--from` suits
# a tree where the earlier steps already ran). A partial run ends with `VERIFY RESULT PARTIAL PASS`, never
# `VERIFY RESULT PASS`: hand off only after the whole gate has passed.
#
# The steps an app doesn't have are left out: `compatibility` needs scripts/check-compatibility.py, `lint` a
# .swiftlint.yml, `app-icon` an icon script with a --check mode, `grammars-package` Packages/Grammars, `signing`
# scripts/check-signing.py, `iphone-build` Sources/Mobile. app.conf may set VERIFY_TEST_WORKERS=N to run the unit
# tests in N processes at once (see mac_build_and_tests).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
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
for name in compatibility generated lint app-icon dependencies ui-boundary verification-fixtures generator automation-package grammars-package \
            xcodegen signing mac-build-and-tests compiler-boundary automation-fixture-build automation scenarios iphone-build no-coverage; do
  if has "$name"; then steps+=("$name"); fi
done
only=""
from=""
while (($#)); do
  case "$1" in
    --only) only=",${2:?--only takes step names, comma-separated},"; shift 2 ;;
    --from) from="${2:?--from takes a step name}"; shift 2 ;;
    -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; echo "Steps: ${steps[*]}"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
for name in ${only//,/ } $from; do
  [[ " ${steps[*]} " == *" $name "* ]] || { echo "unknown step: $name (steps: ${steps[*]})" >&2; exit 2; }
done
partial=$([[ -n "$only$from" ]] && echo 1 || echo 0)
test_workers="${VERIFY_TEST_WORKERS:-}"
reached=$([[ -z "$from" ]] && echo 1 || echo 0)

# Whether a step runs: every step in a full run; with --only, the named ones; with --from, that one and those after.
selected() {
  [[ "$1" == "$from" ]] && reached=1
  if [[ -n "$only" ]]; then [[ "$only" == *",$1,"* ]]; else ((reached)); fi
}

step() {
  local name="$1"; shift
  has "$name" || return 0
  # A step missing from `steps` couldn't be chosen with --only or --from.
  [[ " ${steps[*]} " == *" $name "* ]] || { echo "VERIFY RESULT FAIL: step $name is missing from steps in $0"; exit 1; }
  selected "$name" || return 0
  local code=0 began=$SECONDS took
  "$@" || code=$?
  # A step that timed itself (the iPhone build, which runs beside others) says so in `step_seconds`.
  took="${step_seconds:-$((SECONDS - began))}"
  step_seconds=""
  if ((code)); then
    echo "VERIFY $name FAIL (exit $code, ${took}s)"
    echo "VERIFY RESULT FAIL at $name (${SECONDS}s)"
    exit "$code"
  fi
  echo "VERIFY $name PASS (${took}s)"
}
step_seconds=""

# Whether a step is going to run, asked ahead of its turn (`selected` moves --from's marker, so it can't be asked early).
will_run() {
  if [[ -n "$only" ]]; then [[ "$only" == *",$1,"* ]]; return; fi
  [[ -n "$from" ]] || return 0
  local name
  for name in "${steps[@]}"; do
    [[ "$name" == "$from" ]] && return 0
    [[ "$name" == "$1" ]] && return 1
  done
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

# With VERIFY_TEST_WORKERS set, the unit tests run in that many processes at once, a test class in one process at a
# time: a test may share state with its own class's tests, never with another class's (a fixed path, port, or launchd
# label would collide), so an app opts in once its tests hold to that. Run that way, xcodebuild names the tests that
# failed without what they asserted, so a failed run ends with each failure's message and place, read from the
# result bundle this run wrote.
mac_build_and_tests() {
  local started code=0 bundle parallel=()
  [[ -z "$test_workers" ]] || parallel=(-parallel-testing-enabled YES -parallel-testing-worker-count "$test_workers")
  started="$(mktemp "${TMPDIR:-/tmp}/verify-tests-started.XXXXXX")"
  xcode build -scheme "$app" -destination 'platform=macOS' ${parallel[@]+"${parallel[@]}"} build test || code=$?
  if ((code)); then
    bundle="$(find build/Logs/Test -maxdepth 1 -name '*.xcresult' -newer "$started" 2>/dev/null | sort | tail -1)"
    [[ -z "$bundle" ]] || python3 "$SCRIPT_DIR/test-failures.py" "$bundle" || true
  fi
  rm -f "$started"
  return "$code"
}

# The iPhone build runs beside the Mac steps that follow the Mac build (the probes, the fixture, the scenarios), which
# leave most cores idle, and is collected at its own step, where its output is printed so the log stays in step
# order. It has its own derived data (build-ios), so the two builds share nothing but the generated project.
iphone_pid=""
iphone_log=""
iphone_time=""
start_iphone_build() {
  iphone_log="$(mktemp "${TMPDIR:-/tmp}/verify-iphone-build.XXXXXX")"
  iphone_time="$(mktemp "${TMPDIR:-/tmp}/verify-iphone-time.XXXXXX")"
  (
    began=$SECONDS code=0
    xcodebuild -quiet -project "$project" -derivedDataPath build-ios -scheme "${app}Mobile" \
      -destination 'generic/platform=iOS Simulator' "${xcode_flags[@]}" build > "$iphone_log" 2>&1 || code=$?
    echo $((SECONDS - began)) > "$iphone_time"
    exit "$code"
  ) &
  iphone_pid=$!
}
finish_iphone_build() {
  local code=0
  wait "$iphone_pid" || code=$?
  iphone_pid=""
  drop_noise < "$iphone_log"
  step_seconds="$(cat "$iphone_time" 2>/dev/null || true)"
  return "$code"
}
# A step that fails while the iPhone build is still going ends the run: stop the build with it.
cleanup() {
  [[ -z "$iphone_pid" ]] || kill "$iphone_pid" 2>/dev/null || true
  [[ -z "$iphone_log" ]] || rm -f "$iphone_log" "$iphone_time"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# The wire fingerprint against ServerProtocol.version and the migration list against HEAD's (a second, with its
# fixture tests): a change that needs a protocol bump or renumbered migration fails before anything builds.
# (An app without those scripts skips the step.)
compatibility() { python3 scripts/check-compatibility.py && python3 scripts/test-compatibility.py; }
# The shared packages' own tests; the HTTP listener's only for an app that serves HTTP.
automation_package() {
  swift test --package-path "$MONOREPO_ROOT/Packages/AppAutomation"
  [[ -z "$http" ]] || swift test --package-path "$MONOREPO_ROOT/Packages/AppAutomationHTTP"
}
step compatibility compatibility
step generated "$SCRIPT_DIR/generate-api.sh" --check
# The app's own sources, then the shared packages (their rule set is Packages/.swiftlint.yml), with the app's SwiftLint.
lint() {
  mise exec -- swiftlint lint --strict --quiet || return
  mise exec -- bash -c 'cd "$1" && swiftlint lint --strict --quiet' _ "$MONOREPO_ROOT/Packages"
}
step lint lint
step app-icon swift scripts/generate-app-icon.swift --check
step dependencies python3 "$SCRIPT_DIR/check-dependencies.py"
step ui-boundary python3 "$SCRIPT_DIR/check-ui-boundary.py"
step verification-fixtures python3 "$SCRIPT_DIR/test-verification.py"
step generator python3 "$SCRIPT_DIR/test-generator.py"
step automation-package automation_package
step grammars-package swift test --package-path Packages/Grammars
step xcodegen mise exec -- xcodegen generate
step signing python3 scripts/check-signing.py
step mac-build-and-tests mac_build_and_tests
iphone=0
if has iphone-build && will_run iphone-build; then iphone=1; start_iphone_build; fi
step compiler-boundary python3 "$SCRIPT_DIR/test-compiler-boundary.py"
step automation-fixture-build xcode build -scheme "${app}AutomationFixture" -destination 'platform=macOS' build
step automation python3 scripts/test-automation.py
step scenarios python3 "$SCRIPT_DIR/test-scenarios.py"
if ((iphone)); then step iphone-build finish_iphone_build; fi
step no-coverage "$TOOLS_DIR/verify-no-coverage.sh" "build/Build/Products/Debug/$app.app"
if ((partial)); then
  echo "VERIFY RESULT PARTIAL PASS (${only:+only ${only:1:${#only}-2}}${from:+from $from}, ${SECONDS}s): run the whole gate before handing off."
  exit 0
fi
echo "PASS: generated sources, UI boundaries, operation coverage, transport scenarios, and platform builds."
echo "VERIFY RESULT PASS (${SECONDS}s)"
