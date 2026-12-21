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
  App/{DashboardModel,DriveMonitor,VehicleHealthMonitor,DiagnosticLocalStore}.swift \
  "$harness"/{Doubles,Recovery}.swift .build/debug/CarGaugeCore.build/*.swift.o -o "$tmp/test-recovery"
(cd "$tmp" && HOME="$tmp" XDG_CONFIG_HOME="$tmp/config" LD_LIBRARY_PATH="$tmp:${LD_LIBRARY_PATH:-}" ./test-recovery)
