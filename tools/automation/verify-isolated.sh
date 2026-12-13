#!/usr/bin/env bash
# Runs the app's gate (scripts/verify.sh) on a private copy of its checkout, so chats sharing the working tree don't
# collide in build/ and a gate run doesn't fail on another chat's half-finished edits. `scripts/verify.sh --chat` (and
# the app's other isolated options below) come here, in every app; Agents also keeps scripts/verify-isolated.sh, a
# wrapper. At most two run at once, across all apps, each in a slot of its own; a third waits for a slot. Each slot
# keeps a copy per app between runs, in ~/Library/Caches/agents-verify/<App>/slot-<n>, brought up to this checkout by
# rewriting only the files that differ (tools/lib/copy-checkout.sh, sync_checkout), so its builds are incremental: a
# fresh copy of Agents built everything again, 81 s for the Mac app alone, where one changed view file takes 18 s.
# Everything it prints is also saved to a log (two days, in /tmp/agents-verify/logs): it prints `VERIFY LOG <path>` as
# it starts, and a failed run ends with that path again and the failing step's last lines, so a filter like
# `grep ^VERIFY` never costs a rerun to see the error.
#
# It runs only the steps the change can reach (verify.sh --scope auto: a change to one view file builds the Mac app
# and skips the iPhone build, the scenarios, and the tests that can't see it). That is the gate for pushing; the
# nightly full run (--head --full --cold) checks that HEAD passes every step, which skipping rests on.
#
#   scripts/verify.sh --chat [<id>]       # HEAD plus only this chat's own lines (docs/change-ledger.md in Agents), by
#                                         # default $AGENTS_CHAT_ID's; a pass is recorded for `agents chat commit` (a
#                                         # --paths pass isn't). For a folder other chats share: a Space's worktree,
#                                         # or an app several chats edit at once. It stops at once when a file the
#                                         # chat edited has lines no chat is credited with (a shell edit, a
#                                         # generator's output), or lines it edited that one of those changed again:
#                                         # claim yours, or add --allow-unknown if they're another chat's
#   scripts/verify.sh --paths a.swift docs/  # HEAD plus only these changed files and folders (your own work)
#   scripts/verify.sh --isolated          # the whole working tree, as it is now, in the private copy
#   scripts/verify.sh --head              # HEAD alone, nobody's uncommitted changes
#   --full (or --scope all)               # every step, whatever changed
#   --cold                                # start the slot's copy afresh (a cold build), e.g. to rule out a stale
#                                         # build folder behind a failure that makes no sense
#
# With --paths, when the build can't find a name that a changed file left out of the copy declares (another chat's
# work that a file you listed already uses), a `VERIFY HINT` line names that file.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=../lib/macapp.sh
source "$SCRIPT_DIR/../lib/macapp.sh"
macapp_resolve_root
repo="$APP_ROOT"
cd "$repo"
# shellcheck source=../lib/copy-checkout.sh
source "$TOOLS_DIR/lib/copy-checkout.sh"
paths=()
chat=""
allow_unknown=0
head_only=0
scope=auto
cold=0
while (($#)); do
  case "$1" in
    # The copy now stays anyway (in the slot's cache folder, which the run prints).
    --keep|--isolated) ;;
    --head) head_only=1 ;;
    --full) scope=all ;;
    --scope) scope="${2:?--scope takes auto or all}"; shift
             [[ "$scope" == auto || "$scope" == all ]] || { echo "--scope takes auto or all" >&2; exit 2; } ;;
    --cold) cold=1 ;;
    --chat) if (($# > 1)) && [[ "$2" != --* ]]; then chat="$2"; shift; else chat="${AGENTS_CHAT_ID:-}"; fi
            [[ -n "$chat" ]] || { echo "--chat needs a chat ID outside an Agents chat" >&2; exit 2; } ;;
    --allow-unknown) allow_unknown=1 ;;
    --paths) shift; while (($#)) && [[ "$1" != --* ]]; do paths+=("$1"); shift; done; continue ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

# HEAD plus only the given paths (--paths): every other change in the tree (another chat's) goes back to HEAD. A path
# is a file or a folder (everything changed under it, new files included), relative to the repository or absolute.
if ((head_only)) && { ((${#paths[@]})) || [[ -n "$chat" ]]; }; then echo "--head doesn't go with --paths or --chat" >&2; exit 2; fi
keepers=()
kept() {
  local keeper
  for keeper in "${keepers[@]}"; do [[ "$1" == "$keeper" || "$1" == "$keeper"/* ]] && return 0; done
  return 1
}
if ((${#paths[@]})); then
  for given in "${paths[@]}"; do
    given="${given#"$repo"/}"; given="${given#./}"; given="${given%/}"
    keepers+=("$given")
  done
  # A renamed file (`git mv`) goes in whole: either name keeps both, where listing only the new one put the old file
  # back in the copy beside it (2026-11-24).
  while IFS=$'\t' read -r status from to; do
    [[ "$status" == R* ]] || continue
    if kept "$from" || kept "$to"; then keepers+=("$from" "$to"); fi
  done < <(git -C "$repo" --no-optional-locks diff --relative --name-status -M HEAD)
  # A path that matches no change would gate HEAD alone and pass without testing anything of yours. Checked before
  # the copy is made, so a typo fails in a second. --no-renames lists both names of a renamed file (`git mv`), which
  # a plain diff folds into the new one, so the old name passes here and its deletion reaches the copy.
  current="$(git -C "$repo" --no-optional-locks diff --relative --name-only --no-renames HEAD; git -C "$repo" --no-optional-locks ls-files --others --exclude-standard)"
  unmatched=()
  for keeper in "${keepers[@]}"; do
    grep -qxF -e "$keeper" <<<"$current" || grep -qF -e "$keeper/" <<<"$current" || unmatched+=("$keeper")
  done
  if ((${#unmatched[@]})); then
    # Starts with VERIFY so a `grep ^VERIFY` filter shows it, as it does every other result.
    echo "VERIFY RESULT FAIL --paths: no uncommitted change at ${unmatched[*]} (git status shows nothing there). List the files or folders you changed." >&2
    exit 2
  fi
fi

# The chat's candidate (docs/change-ledger.md): HEAD with only its own lines, as a tree the copy takes its files from.
tree="" base=""
if [[ -n "$chat" ]]; then
  ((${#paths[@]} == 0)) || { echo "--chat and --paths don't go together" >&2; exit 2; }
  candidate="$(agents chat candidate "$chat" --json)" || { echo "VERIFY RESULT FAIL --chat: agents chat candidate failed" >&2; exit 2; }
  IFS=$'\t' read -r tree base checkout < <(python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]
print(d["tree"], d["baseCommit"], d.get("checkout", ""), sep="\t")' <<<"$candidate")
  # The candidate is of the chat's own checkout; gating it against another repository's HEAD failed as "HEAD moved"
  # and sent a chat looking for a commit that never happened (2026-12-10).
  if [[ -n "$checkout" && "$(cd "$checkout" 2>/dev/null && pwd -P)" != "$repo" ]]; then
    echo "VERIFY RESULT FAIL --chat: chat $chat's changes are recorded in $checkout, not in $repo; run the gate there" >&2
    exit 2
  fi
  [[ "$base" == "$(git -C "$repo" rev-parse HEAD)" ]] || { echo "VERIFY RESULT FAIL --chat: HEAD moved while the candidate was built; run again" >&2; exit 2; }
  # Lines no chat is credited with (a shell edit, a generator's output) stay out of the candidate. In a file this chat
  # edited they're usually its own, and building without them fails minutes later on a missing name, as it did for two
  # chats on 2026-12-02: stop now and say how to claim them. In other files they may be another chat's, so only name
  # them, for when the build can't find something. The same goes for a conflict of only this chat and an unreported
  # edit (its own lines it changed again with a shell or a generator), which stays out too: a claim takes it, and
  # building without it failed to compile, or sent chats to --paths, which records no pass (2026-12-04). A conflict
  # with another chat stays out and no claim takes it: name the files and the chat, and build without them.
  ledger="$(agents chat diff "$chat" --all true --summary true --json | python3 -c '
import json, sys
chat = sys.argv[1]
for f in json.load(sys.stdin)["data"]["files"]:
    regions = f["regions"]
    lines = lambda kept: sum(r["liveLines"] or r["headLines"] for r in regions if kept(r))
    unknown = lines(lambda r: r["verdict"] == "unknown")
    if unknown:
        print("own" if any(chat in r["chats"] for r in regions) else "other", unknown, f["path"])
    mine = lines(lambda r: r["verdict"] == "conflict" and r["chats"] == [chat])
    if mine:
        print("mine", mine, f["path"])
    shared = sorted({c for r in regions if r["verdict"] == "conflict" and chat in r["chats"] for c in r["chats"] if c != chat})
    if shared:
        print("shared", lines(lambda r: r["verdict"] == "conflict" and chat in r["chats"] and len(r["chats"]) > 1), f["path"], ",".join(shared))' "$chat")" || ledger=""
  own=() other=() mine=() shared=()
  while read -r kind lines path chats; do
    [[ -n "$path" ]] || continue
    case "$kind" in
      own) own+=("$path") ;;
      mine) mine+=("$path") ;;
      shared) shared+=("$path (chat ${chats//,/, chat })") ;;
      *) other+=("$path") ;;
    esac
  done <<<"$ledger"
  if ((${#other[@]})); then
    echo "VERIFY HINT --chat: no chat is credited with the changes in ${other[*]}, so the build leaves them out. If your shell or a generator you ran made them, claim them: agents chat claim $chat <file>..."
  fi
  if ((${#shared[@]})); then
    echo "VERIFY HINT --chat: lines this chat and another changed both are a conflict, which the build leaves out and no claim takes: ${shared[*]}. If the build can't find something, that's why; \`agents chat diff $chat\` shows them. If you need those lines, move your work to a worktree of your own rather than building a commit by hand (\`agents skill changes\`)."
  fi
  if ((${#own[@]})) && ((!allow_unknown)); then
    echo "VERIFY RESULT FAIL --chat: files this chat edited have lines no chat is credited with, which the build would leave out: ${own[*]}. If your shell or a generator you ran made them, claim them and run again: agents chat claim $chat ${own[*]}. Check \`agents chat diff $chat\` first: a claim takes every such line in a file, another chat's shell edits too. If they're another chat's, run again with --allow-unknown." >&2
    exit 2
  fi
  if ((${#mine[@]})) && ((!allow_unknown)); then
    echo "VERIFY RESULT FAIL --chat: lines this chat edited were changed again by an edit no chat reported (a shell, a script, a generator), a conflict the build would leave out: ${mine[*]}. If that was your own shell or generator, claim them and run again: agents chat claim $chat ${mine[*]}. If another chat's shell changed your lines, run again with --allow-unknown." >&2
    exit 2
  fi
fi

root=/tmp/agents-verify
slots=2
mkdir -p "$root/slots"

# Copies whose run is gone (killed before its cleanup) are removed first, so leftovers can't pile up.
for dir in "$root"/copy-*; do
  [[ -d "$dir" ]] || continue
  owner="$(cat "$dir/.verify-owner" 2>/dev/null || true)"
  if [[ -z "$owner" ]] || ! kill -0 "$owner" 2>/dev/null; then rm -rf "$dir"; fi
done

# A run killed between creating and naming its copy leaves only an empty staging folder.
find "$root" -maxdepth 1 -name '.new-*' -mmin +1 -exec rm -rf {} + 2>/dev/null || true

# A slot is a directory holding the owner's PID; a dead owner's slot is reclaimed.
slot=""
announced=0
while [[ -z "$slot" ]]; do
  for n in $(seq 1 "$slots"); do
    candidate="$root/slots/$n"
    if mkdir "$candidate" 2>/dev/null; then echo $$ > "$candidate/pid"; slot="$candidate"; break; fi
    owner="$(cat "$candidate/pid" 2>/dev/null || true)"
    if [[ -n "$owner" ]] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$candidate"; fi
  done
  if [[ -z "$slot" ]]; then
    ((announced)) || echo "Two gate runs are already going; waiting for one to finish…" >&2
    announced=1
    sleep 5
  fi
done

logs="$root/logs"
mkdir -p "$logs"
find "$logs" -name '*.log' -mmin +2880 -delete 2>/dev/null || true
log="$logs/$(date +%Y%m%d-%H%M%S)-$$.log"
echo "VERIFY LOG $log" | tee "$log"

cleanup() { rm -rf "$slot"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# The slot's own copy of this app, kept between runs (tools/lib/copy-checkout.sh, sync_checkout): a monorepo checkout
# with a shared clone at HEAD and the working tree laid over it, its build output from the slot's last run left in
# place, so Xcode rebuilds only what changed. Ignored inputs the build needs (Vendor/Ghostty's prebuilt frameworks,
# Local.xcconfig) and resolved packages come along. --cold starts it afresh. A copy per app, so two apps taking turns
# in a slot don't each rebuild from cold. Holding the slot, this run also removes the slot's copy from before copies
# were per app (Agents' only, at agents-verify/slot-<n>): no other run can be using it.
caches="$HOME/Library/Caches/agents-verify"
rm -rf "$caches/slot-${slot##*/}"
cache="$caches/$APP_NAME/slot-${slot##*/}"
((cold)) && rm -rf "$cache"
mkdir -p "$cache"
sync_checkout "$repo" "$cache/checkout"
if ((SYNC_COLD)); then echo "Slot ${slot##*/}: a new copy at $cache, so this run builds everything" | tee -a "$log" >&2
else echo "Slot ${slot##*/}: the copy at $cache, synced; builds are incremental" | tee -a "$log" >&2; fi

if ((${#paths[@]})) || ((head_only)); then
  # Listed in full first: git commands reading the index while the loop's checkouts write it would collide on its lock.
  changes="$(git -C "$COPY_APP" diff --relative --name-only --no-renames HEAD; git -C "$COPY_APP" ls-files --others --exclude-standard)"
  left_out=()
  while IFS= read -r changed; do
    [[ -n "$changed" ]] || continue
    # The owner file is untracked too; without it another run's sweep (above) deletes this copy mid-build.
    [[ "$changed" == .verify-owner ]] && continue
    kept "$changed" && continue
    left_out+=("$changed")
    if git -C "$COPY_APP" cat-file -e "HEAD:./$changed" 2>/dev/null; then git -C "$COPY_APP" checkout -q HEAD -- "$changed"
    else rm -f "$COPY_APP/$changed"; fi
  done <<<"$changes"
  if ((head_only)); then echo "Verifying HEAD alone" | tee -a "$log" >&2
  else echo "Verifying HEAD plus: ${paths[*]}" | tee -a "$log" >&2; fi
elif [[ -n "$chat" ]]; then
  # Each changed file takes the candidate's version; one the candidate doesn't have goes.
  prefix="$(git -C "$repo" rev-parse --show-prefix)"
  changes="$(git -C "$COPY_APP" diff --relative --name-only --no-renames HEAD; git -C "$COPY_APP" ls-files --others --exclude-standard)"
  while IFS= read -r changed; do
    [[ -n "$changed" && "$changed" != .verify-owner ]] || continue
    if git -C "$COPY_APP" cat-file -e "$tree:$prefix$changed" 2>/dev/null; then git -C "$COPY_APP" cat-file blob "$tree:$prefix$changed" > "$COPY_APP/$changed"
    else rm -f "$COPY_APP/$changed"; fi
  done <<<"$changes"
  echo "Verifying chat $chat's own changes: tree $tree on $base" | tee -a "$log" >&2
else
  echo "Verifying the working tree as it is now (other chats' unfinished edits included)" | tee -a "$log" >&2
fi

# The shared code's own changes (tools/, Packages/), for the scope: the copy has them as they are in the working tree.
VERIFY_SHARED_CHANGES="$( { git -C "$MONOREPO_ROOT" --no-optional-locks diff --name-only --no-renames HEAD -- tools Packages;
  git -C "$MONOREPO_ROOT" --no-optional-locks ls-files --others --exclude-standard -- tools Packages; } 2>/dev/null || echo tools/automation/unknown)"
export VERIFY_SHARED_CHANGES
# The gate inside the copy records nothing itself: this script records the chat's pass, for the candidate it built.
export VERIFY_IN_COPY=1

cd "$COPY_APP"
code=0
scripts/verify.sh --scope "$scope" 2>&1 | tee -a "$log" || code=$?
if ((code == 0)) && [[ -n "$chat" ]]; then
  agents chat verified "$chat" --tree "$tree" --base "$base" >/dev/null && echo "VERIFY CANDIDATE $tree passed; agents chat commit can land it" | tee -a "$log"
fi
if ((code)); then
  echo "VERIFY LOG $log (the failing step's last lines follow)"
  # The failing step's output: everything after the last step that passed, up to its FAIL line.
  awk '/^VERIFY [^ ]+ PASS( |$)/ { buf = ""; next } /^VERIFY [^ ]+ FAIL/ { printf "%s", buf; exit } { buf = buf $0 "\n" }' "$log" | tail -40
  # A file of yours can hold another chat's hunk that needs a file of theirs, which the copy went without, so the
  # build can't find a name (2026-11-26: "cannot find 'SystemBrowserLink' in scope" cost a gate run). Names a
  # left-out file that declares it.
  if ((${#paths[@]})) && ((${#left_out[@]})); then
    { grep -oE "cannot find (type )?'[A-Za-z_][A-Za-z0-9_]*' in scope" "$log" || true; } | sed -E "s/.*'(.*)'.*/\1/" | sort -u |
      while IFS= read -r name; do
        for file in "${left_out[@]}"; do
          [[ "$file" == *.swift && -f "$repo/$file" ]] || continue
          if grep -qE "(class|struct|enum|protocol|actor|typealias|func|var|let|extension|case)[[:space:]]+$name([^A-Za-z0-9_]|$)" "$repo/$file"; then
            echo "VERIFY HINT the build can't find '$name', which $file declares (changed or new, and not in --paths). If a file you listed holds another chat's hunk that uses it, add $file to --paths." | tee -a "$log"
          fi
        done
      done
  fi
fi
exit "$code"
