# Private copies of one app's checkout, for gate runs and clean installs that mustn't collide with
# other chats' edits or builds. Source it, then call:
#
#   copy_checkout APP_DIR COPY_DIR
#
# APP_DIR is the app's repository (or a worktree of it), with tools/ and Packages/ beside it.
# COPY_DIR (empty) gets the same layout: the app as a --shared clone (objects borrowed, nothing
# copied) at APP_DIR's HEAD with APP_DIR's working files laid over it as APFS clones, and
# tools/ and Packages/ cloned beside it as they are now. So the copy has the working tree's
# edits, untracked files, and ignored build inputs (Vendor/, Local.xcconfig, resolved packages),
# but no build output and no generated .xcodeproj. Its git is its own: a reset or checkout there
# never touches the real index, even when APP_DIR is a worktree (whose .git is only a pointer).
# Sets COPY_APP to the app's folder inside the copy.

copy_checkout() {
    local app_dir="$1" copy="$2" top common git_dir head name shared entry path
    top="$(git -C "$app_dir" rev-parse --show-toplevel)"
    [[ -z "$(git -C "$app_dir" rev-parse --show-prefix)" ]] || { echo "copy_checkout: $app_dir is not the top of the app's repository" >&2; return 1; }
    common="$(git -C "$app_dir" rev-parse --path-format=absolute --git-common-dir)"
    git_dir="$(git -C "$app_dir" rev-parse --path-format=absolute --git-dir)"
    head="$(git -C "$app_dir" rev-parse HEAD)"
    # The app's name is its main checkout's folder, also when APP_DIR is a worktree.
    if [[ "$git_dir" != "$common" && "$(basename "$common")" == .git ]]; then name="$(basename "$(dirname "$common")")"; else name="$(basename "$top")"; fi
    # tools/ and Packages/ sit beside the app; beside a worktree they are links to the real ones.
    shared="$(cd -P "$top/../tools" 2>/dev/null && cd .. && pwd -P)" || { echo "copy_checkout: no tools/ beside $top" >&2; return 1; }

    mkdir -p "$copy"
    git clone -q --shared --no-checkout --no-tags "$common" "$copy/$name"
    git -C "$copy/$name" checkout -q --detach "$head"
    COPY_APP="$copy/$name"
    # mise trusts the copy's mise.toml (its [env] section needs trust) from the start, where a fresh copy is untrusted
    # and one gate run failed with "Config files in .../mise.toml are not trusted" (2026-11-26). Both spellings,
    # since /tmp is /private/tmp.
    export MISE_TRUSTED_CONFIG_PATHS="$copy:$(cd "$copy" && pwd -P)${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"

    # The working tree on top: the app's files, then the shared folders.
    for entry in "$top"/* "$top"/.[!.]*; do
        [[ -e "$entry" ]] || continue
        case "$(basename "$entry")" in .git|build|build-*|*.xcodeproj|.DS_Store|dist) continue ;; esac
        /bin/cp -cRp "$entry" "$COPY_APP/"
    done
    for entry in tools Packages; do
        [[ -d "$shared/$entry" ]] && /bin/cp -cRp "$shared/$entry" "$copy/$entry"
    done
    # Files deleted in the working tree stay deleted in the copy.
    while IFS= read -r path; do
        [[ -n "$path" ]] && rm -f "$COPY_APP/$path"
    done < <(git -C "$top" ls-files --deleted)
    # Resolved packages, so nothing downloads again.
    for path in build/SourcePackages build-ios/SourcePackages build/iphone/SourcePackages; do
        if [[ -d "$top/$path" ]]; then mkdir -p "$COPY_APP/$(dirname "$path")"; /bin/cp -cRp "$top/$path" "$COPY_APP/$path"; fi
    done
}

#   sync_checkout APP_DIR COPY_DIR
#
# The same copy, kept between runs so its build output stays warm: the first call makes it with copy_checkout, and
# later calls bring it up to APP_DIR as it is now by rewriting only the files that differ. Xcode then rebuilds only
# what those files reach (one view file: an 18 s build, where a fresh copy built for 81 s, 2026-12-03). The copy has
# to stay at one path: derived data records absolute paths, and a warm build folder moved to another copy rebuilt in
# full. Its git moves to APP_DIR's HEAD without touching files; the files come from APP_DIR, keeping their times, so
# an unchanged file is never rewritten and a changed one always is. Build output (build/, build-*/, SwiftPM's .build)
# stays. Sets COPY_APP, and SYNC_COLD=1 when it had to make the copy afresh.
sync_checkout() {
    local app_dir="$1" copy="$2" top common git_dir head name shared entry path
    top="$(git -C "$app_dir" rev-parse --show-toplevel)"
    common="$(git -C "$app_dir" rev-parse --path-format=absolute --git-common-dir)"
    head="$(git -C "$app_dir" rev-parse HEAD)"
    SYNC_COLD=0
    # Made from another repository, or never finished (the marker is written last): start again.
    if [[ "$(cat "$copy/.sync-source" 2>/dev/null)" != "$common" ]]; then
        rm -rf "$copy"
        copy_checkout "$app_dir" "$copy" || return
        echo "$common" > "$copy/.sync-source"
        SYNC_COLD=1
        return
    fi
    git_dir="$(git -C "$app_dir" rev-parse --path-format=absolute --git-dir)"
    if [[ "$git_dir" != "$common" && "$(basename "$common")" == .git ]]; then name="$(basename "$(dirname "$common")")"; else name="$(basename "$top")"; fi
    shared="$(cd -P "$top/../tools" 2>/dev/null && cd .. && pwd -P)" || { echo "sync_checkout: no tools/ beside $top" >&2; return 1; }
    COPY_APP="$copy/$name"
    export MISE_TRUSTED_CONFIG_PATHS="$copy:$(cd "$copy" && pwd -P)${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
    git -C "$COPY_APP" update-ref --no-deref HEAD "$head"
    git -C "$COPY_APP" read-tree "$head"
    rsync -a --delete --exclude=/.git --exclude=/build --exclude='/build-*' --exclude='/*.xcodeproj' --exclude=/dist \
        --exclude=.build --exclude=.swiftpm --exclude=.DS_Store "$top/" "$COPY_APP/"
    for entry in tools Packages; do
        [[ -d "$shared/$entry" ]] && rsync -a --delete --exclude=.build --exclude=.swiftpm --exclude=.DS_Store "$shared/$entry/" "$copy/$entry/"
    done
    for path in build/SourcePackages build-ios/SourcePackages build/iphone/SourcePackages; do
        if [[ -d "$top/$path" ]]; then mkdir -p "$COPY_APP/$path"; rsync -a --delete "$top/$path/" "$COPY_APP/$path/"; fi
    done
    git -C "$COPY_APP" update-index -q --refresh >/dev/null 2>&1 || true
}
