#!/usr/bin/env bash
# Linux, after swift test. These substitutes never enter an Apple target.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
harness=Tests/RecoveryHarness
for module in Combine UserNotifications; do
  swiftc -swift-version 6 -emit-library -emit-module -module-name "$module" \
    "$harness/$module.swift" -o "$tmp/lib$module.so"
done
swiftc -swift-version 6 -D DEBUG -D CARGAUGE_APPLICATION \
  -I .build/debug/Modules -I Sources/CSQLite -I "$tmp" -L "$tmp" -lCombine -lUserNotifications \
  App/{DashboardModel,OutsideMonitor,DriveMonitor,VehicleHealthMonitor,DiagnosticLocalStore}.swift \
  "$harness"/{Doubles,Recovery}.swift .build/debug/CarGaugeCore.build/*.swift.o -o "$tmp/test-recovery"
for scenario in normal failed late; do
  mkdir "$tmp/$scenario"
  (cd "$tmp/$scenario" && HOME="$PWD" XDG_CONFIG_HOME="$PWD/config" \
    LD_LIBRARY_PATH="$tmp:${LD_LIBRARY_PATH:-}" "$tmp/test-recovery" "$scenario")
done
