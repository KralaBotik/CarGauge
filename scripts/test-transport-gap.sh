#!/usr/bin/env bash
# The app's actual BLETransport, with only the platform and device substituted.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
harness=Tests/RecoveryHarness
base="${GAP_BASE:-.}"
flags=()
if ! grep -q 'public struct BLEExchangeProgress' "$base/Sources/CarGaugeCore/CarPlayDiagnosticJournal.swift"; then
    flags=(-D LEGACY_GAP)
fi
swiftc -swift-version 6 -emit-library -emit-module -module-name Combine "$harness/Combine.swift" -o "$tmp/libCombine.so"
swiftc -swift-version 6 -D GATT_DRIVER -emit-library -emit-module -module-name CoreBluetooth \
  "$harness"/{CoreBluetooth,GATT}.swift -o "$tmp/libCoreBluetooth.so"
swiftc -swift-version 6 "${flags[@]}" -I "$base/.build/debug/Modules" -I "$base/Sources/CSQLite" \
  -I "$tmp" -L "$tmp" -lCombine -lCoreBluetooth "$base/App/Bluetooth/BLETransport.swift" \
  "$harness/TransportGap.swift" "$base"/.build/debug/CarGaugeCore.build/*.swift.o -o "$tmp/gatt"
LD_LIBRARY_PATH="$tmp:${LD_LIBRARY_PATH:-}" "$tmp/gatt" "${1:-3.2}"
