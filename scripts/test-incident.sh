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
scenarios=("${@}")
if (( $# == 0 )); then scenarios=(delegates delay handshake join radio noData foreground-held foreground-pending foreground-failed foreground-manual foreground-disabled 170.243); fi
for scenario in "${scenarios[@]}"; do
  mkdir "$tmp/$scenario"
  (cd "$tmp/$scenario" && HOME="$PWD" XDG_CONFIG_HOME="$PWD/config" \
    LD_LIBRARY_PATH="$tmp:${LD_LIBRARY_PATH:-}" "$tmp/replay" "$scenario")
done
