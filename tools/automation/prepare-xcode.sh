#!/usr/bin/env bash
# Xcode ignores a dependency package's Package.resolved. Seed its disposable workspace
# from the app's committed lock after every XcodeGen regeneration (project.yml's postGenCommand,
# which XcodeGen runs from the app's folder).
set -euo pipefail
[[ $# == 1 && -d "$1" && "$1" == *.xcodeproj ]] || { echo 'usage: prepare-xcode.sh App.xcodeproj (from the app folder)' >&2; exit 2; }
python3 "$(dirname "${BASH_SOURCE[0]}")/check-dependencies.py"
lock_dir="$1/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$lock_dir"
cp Configuration/Package.resolved "$lock_dir/Package.resolved"
