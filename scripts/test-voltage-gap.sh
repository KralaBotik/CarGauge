#!/usr/bin/env bash
# Run after swift test. Real wall-clock stalls on isolated Linux main executors.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
harness=Tests/RecoveryHarness
base="${GAP_BASE:-.}"
flags=()
if ! grep -q 'public struct BLEExchangeProgress' "$base/Sources/CarGaugeCore/CarPlayDiagnosticJournal.swift"; then
  flags=(-D LEGACY_GAP)
fi
for module in Combine UserNotifications CoreBluetooth; do
  swiftc -swift-version 6 -emit-library -emit-module -module-name "$module" \
    "$harness/$module.swift" -o "$tmp/lib$module.so"
done
swiftc -swift-version 6 "${flags[@]}" -D DEBUG -D CARGAUGE_APPLICATION \
  -I "$base/.build/debug/Modules" -I "$base/Sources/CSQLite" -I "$tmp" -L "$tmp" -lCombine -lUserNotifications -lCoreBluetooth \
  "$base"/App/{DashboardModel,OutsideMonitor,DriveMonitor,VehicleHealthMonitor,DiagnosticLocalStore,AdapterWait}.swift \
  "$harness"/{Doubles,VoltageGap}.swift "$base"/.build/debug/CarGaugeCore.build/*.swift.o -o "$tmp/replay"
if (( $# == 0 )); then set -- 30 60 90 139 180 300 600; fi
pids=()
for gap in "$@"; do
  mkdir "$tmp/$gap"
  (cd "$tmp/$gap" && HOME="$PWD" XDG_CONFIG_HOME="$PWD/config" \
    LD_LIBRARY_PATH="$tmp:${LD_LIBRARY_PATH:-}" "$tmp/replay" "$gap") &
  pids+=("$!")
done
status=0
for pid in "${pids[@]}"; do wait "$pid" || status=1; done
exit "$status"
