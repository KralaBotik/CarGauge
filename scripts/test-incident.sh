#!/usr/bin/env bash
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
harness=Tests/RecoveryHarness
for module in Combine UserNotifications CoreBluetooth; do
  swiftc -swift-version 6 -emit-library -emit-module -module-name "$module" \
    "$harness/$module.swift" -o "$tmp/lib$module.so"
done
swiftc -swift-version 6 -D DEBUG -D CARGAUGE_APPLICATION \
  -I .build/debug/Modules -I Sources/CSQLite -I "$tmp" -L "$tmp" -lCombine -lUserNotifications -lCoreBluetooth \
  App/{DashboardModel,OutsideMonitor,DriveMonitor,VehicleHealthMonitor,DiagnosticLocalStore,AdapterWait}.swift \
  "$harness"/{Doubles,Incident}.swift .build/debug/CarGaugeCore.build/*.swift.o -o "$tmp/replay"
(cd "$tmp" && HOME="$tmp" XDG_CONFIG_HOME="$tmp/config" LD_LIBRARY_PATH="$tmp:${LD_LIBRARY_PATH:-}" "$tmp/replay" "${1:-170.243}")
