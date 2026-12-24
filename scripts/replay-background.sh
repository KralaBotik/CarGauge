#!/usr/bin/env bash
# Run after swift build. Optional first argument is a built reference worktree.
set -euo pipefail
module="${1:-.}/.build/debug"
flags=()
if [[ $# == 0 ]]; then flags=(-D PASSPORT_BACKGROUND); fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -parse-as-library -swift-version 6 "${flags[@]}" -I "$module/Modules" -I Sources/CSQLite \
  Tests/BackgroundTrace/Replay.swift "$module"/CarGaugeCore.build/*.swift.o -o "$tmp/replay"
"$tmp/replay"
