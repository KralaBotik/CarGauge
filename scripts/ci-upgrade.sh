#!/usr/bin/env bash
set -euo pipefail

simulator="$1"
simulator_arch="$(uname -m)"
output="$2"
derived="$3"
old="$output/Legacy"
bundle=com.cargauge.prototype
base=bf90000c049f9338ac16b46c234a748bc0258b7f

# Opening an already existing database from the host is not proof that
# the newly installed process ran. Require a real launch from both versions.
wait_for_journal() {
  python3 - "$@" <<'PY'
import json
from pathlib import Path
import sys
import time

folder = Path(sys.argv[1]) / "Library" / "Application Support" / "CarPlayDiagnostics"
expected = set(sys.argv[2:])
deadline = time.monotonic() + 60
while True:
    seen = set()
    for path in folder.glob("CarPlay-*.ndjson"):
        for line in path.read_bytes().splitlines():
            if not line.strip():
                continue
            try:
                entry = json.loads(line)
            except ValueError:
                continue  # a flush can be in progress
            if entry.get("kind") == "processLaunched":
                seen.add(entry["appVersion"])
    if expected <= seen:
        print("VERIFIED: CarPlay journal contains launches of", sorted(expected))
        break
    if time.monotonic() >= deadline:
        raise RuntimeError(f"No persisted processLaunched for {expected - seen}")
    time.sleep(0.5)
PY
}

mkdir -p "$old"
git archive "$base" | tar -xf - -C "$old"
(cd "$old" && xcodegen generate --spec project.yml)
xcodebuild -project "$old/CarGauge.xcodeproj" -scheme CarGauge -configuration Release \
  -destination "platform=iOS Simulator,arch=$simulator_arch,id=$simulator" \
  -derivedDataPath "$old/DerivedData" ONLY_ACTIVE_ARCH=YES build

# Reuse only the disposable simulator created by CI. Install the old product first.
xcrun simctl bootstatus "$simulator" -b
if xcrun simctl get_app_container "$simulator" "$bundle" data >/dev/null 2>&1; then
  xcrun simctl uninstall "$simulator" "$bundle"
fi
old_app="$old/DerivedData/Build/Products/Release-iphonesimulator/CarGauge.app"
new_app="$derived/Build/Products/Release-iphonesimulator/CarGauge.app"
xcrun simctl install "$simulator" "$old_app"
before="$(xcrun simctl get_app_container "$simulator" "$bundle" data)"
xcrun simctl launch "$simulator" "$bundle"
python3 - "$before" <<'PY'
from pathlib import Path
import sqlite3
import sys
import time

path = Path(sys.argv[1]) / "Library" / "Application Support" / "CarGauge" / "History.sqlite3"
for _ in range(60):
    try:
        with sqlite3.connect(path.as_uri() + "?mode=ro", uri=True) as db:
            if db.execute("PRAGMA user_version").fetchone() == (2,):
                print("VERIFIED: The previous Release app created and opened its database.")
                break
    except sqlite3.OperationalError:
        pass
    time.sleep(0.5)
else:
    raise RuntimeError("Previous Release app did not create a working history database")
PY
wait_for_journal "$before" "0.10.0+28"
xcrun simctl terminate "$simulator" "$bundle"
python3 - "$before" "$bundle" <<'PY'
import json
import plistlib
import sqlite3
import sys
from pathlib import Path

destination = Path(sys.argv[1]) / "Library" / "Preferences" / (sys.argv[2] + ".plist")
destination.parent.mkdir(parents=True, exist_ok=True)
destination.write_bytes(plistlib.dumps({
    "appearance": "light",
    "autoConnect": False,
    "outside.mode.v1": "obdOnly",
    "outside.allowApproximate.v1": False,
    "g4fc.warmupGoalC": 57,
    "carGauge.coolantScale.v1": json.dumps([{"lower": -40, "badge": {
        "emoji": "☕", "title": "Свой текст", "shortTitle": "", "tint": "teal"}}]).encode(),
    "carGauge.autonomous-probe-consent": True,
    "autoLiveActivity": True,
    "verifiedOBDAdapter": json.dumps({"id": "00000000-0000-0000-0000-000000000001", "name": "Vgate iCar Pro BLE (CI)"}).encode(),
    "thermalThresholds": json.dumps({"operating": 80, "warning": 108, "critical": 115}).encode(),
}))
history = Path(sys.argv[1]) / "Library" / "Application Support" / "CarGauge" / "History.sqlite3"
with sqlite3.connect(history.as_uri() + "?mode=rw", uri=True) as db:
    assert db.execute("PRAGMA user_version").fetchone() == (2,)
    odometer = {"id": "00000000-0000-0000-0000-000000000091", "date": 800000000.0,
                "odometer": {"value": 123456, "certainty": "exact"}, "engineHours": {"certainty": "unknown"},
                "correction": False, "comment": ""}
    db.execute("INSERT INTO maintenance_entry(kind,id,utc,payload) VALUES(?,?,?,?)",
               ("odometer", odometer["id"], 1778307200.0, json.dumps(odometer).encode("utf-8")))
    db.executescript("""
    INSERT INTO operating_price(effective_utc,kopecks) VALUES(30,6240),(108,6510);
    INSERT INTO trip(id,owner,started_utc,last_utc,finish) VALUES(908,'upgrade-ci',100,105,'engine_stopped');
    INSERT INTO outside_sample(trip_id,utc,source,city,degrees,first_seen)
      VALUES(908,103,'city','Миасс',-18,104);
    INSERT INTO air_reference(trip_id,utc,source,city,degrees,first_seen)
      VALUES(908,103,'obd','',-17,104);
    INSERT INTO gap(trip_id,started_utc,resumed_utc,reason) VALUES(908,101,103,'link_lost');
    INSERT INTO frame(id,trip_id,utc,elapsed,observed,km,base_litres,litres,idle,discontinuous)
      VALUES(909,908,104,4,4,.04,.001,.002,0,0);
    INSERT INTO reading(frame_id,signal,utc,offset,value,quality,bytes)
      VALUES(909,5,103.75,-.25,90,'received','82');
    INSERT INTO fill(id,start_utc,end_utc,km,litres,base_litres,engine_seconds,fuel_seconds,paired_km)
      VALUES(1,20,99,300,24,20,500,500,298);
    """)
PY
xcrun simctl launch "$simulator" "$bundle"
xcrun simctl terminate "$simulator" "$bundle"

# Update in place under the same bundle ID and confirm the seeded defaults survive.
xcrun simctl install "$simulator" "$new_app"
after="$(xcrun simctl get_app_container "$simulator" "$bundle" data)"
python3 - "$old_app" "$new_app" "$after" "$bundle" <<'PY'
import json
import plistlib
import sys
from pathlib import Path

for app, build in zip(sys.argv[1:3], ["28", "30"], strict=True):
    version = "0.10.0" if build == "28" else "0.10.1"
    info = plistlib.loads((Path(app) / "Info.plist").read_bytes())
    assert info["CFBundleVersion"] == build
    assert info["CFBundleShortVersionString"] == version, (app, info["CFBundleShortVersionString"], version)
    assert info["CFBundleIdentifier"] == sys.argv[4], (app, info["CFBundleIdentifier"], sys.argv[4])
p = plistlib.loads((Path(sys.argv[3]) / "Library" / "Preferences" / (sys.argv[4] + ".plist")).read_bytes())
assert "carGauge.daily-standby.v1" not in p
assert p["g4fc.warmupGoalC"] == 57
assert p["outside.mode.v1"] == "obdOnly" and p["outside.allowApproximate.v1"] is False
assert json.loads(p["carGauge.coolantScale.v1"])[0]["badge"]["title"] == "Свой текст"
assert p["appearance"] == "light" and p["autoConnect"] is False and p["autoLiveActivity"] is True
assert json.loads(p["verifiedOBDAdapter"])["id"] == "00000000-0000-0000-0000-000000000001"
assert json.loads(p["thermalThresholds"])["warning"] == 108
assert json.loads(p["verifiedOBDAdapter"])["name"] == "Vgate iCar Pro BLE (CI)"
print("VERIFIED: CarGauge 0.10.0 (28) -> 0.10.1 (30) update preserved preferences and verified adapter")
PY
# Xcode may reinstall the test app and move its data container. Verify the
# database through a direct launch of the actual upgraded app first.
xcrun simctl launch "$simulator" "$bundle"
live_container="$(xcrun simctl get_app_container "$simulator" "$bundle" data)"
wait_for_journal "$live_container" "0.10.0+28" "0.10.1+30"
python3 - "$live_container" <<'PY'
import sqlite3
import sys
import time
from pathlib import Path

history = Path(sys.argv[1]) / "Library" / "Application Support" / "CarGauge" / "History.sqlite3"
deadline = time.monotonic() + 30
last_state = "database file missing"
while True:
    try:
        with sqlite3.connect(history.as_uri() + "?mode=ro", uri=True, timeout=1) as db:
            version = db.execute("PRAGMA user_version").fetchone()
            last_state = f"user_version={version[0]}"
            if version == (2,):
                assert db.execute("SELECT effective_utc,kopecks FROM operating_price ORDER BY effective_utc").fetchall() == [(30,6240),(108,6510)]
                assert db.execute("SELECT trip_id,source,degrees FROM air_reference").fetchall() == [(908,"obd",-17.0)]
                assert db.execute("SELECT started_utc,resumed_utc,reason FROM gap WHERE trip_id=908").fetchall() == [(101,103,"link_lost")]
                assert db.execute("PRAGMA foreign_key_check").fetchall() == []
                assert db.execute("SELECT city,degrees FROM outside_sample WHERE trip_id=908").fetchone() == ("Миасс",-18.0)
                assert db.execute("PRAGMA quick_check").fetchone() == ("ok",)
                assert db.execute("SELECT owner, finish FROM trip WHERE id=908").fetchone() == ("upgrade-ci", "engine_stopped")
                assert db.execute("SELECT value, bytes FROM reading WHERE frame_id=909").fetchone() == (90.0, "82")
                assert db.execute("SELECT km,litres,base_litres FROM fill").fetchone() == (300.0, 24.0, 20.0)
                assert db.execute("SELECT json_extract(CAST(payload AS TEXT), '$.odometer.value') "
                                  "FROM maintenance_entry WHERE kind='odometer'").fetchone() == (123456,)
                break
    except sqlite3.OperationalError as error:
        last_state = str(error)
    if time.monotonic() >= deadline:
        raise RuntimeError(f"Release did not migrate the seeded SQLite database at {history}: {last_state}")
    time.sleep(0.5)
print("VERIFIED: SQLite trip, raw PID, fuel prices and calibration survived app upgrade")
PY
xcrun simctl terminate "$simulator" "$bundle"

xcodebuild -project CarGauge.xcodeproj -scheme CarGauge -configuration Release \
  -destination "platform=iOS Simulator,arch=$simulator_arch,id=$simulator" \
  -derivedDataPath "$derived" -parallel-testing-enabled NO ONLY_ACTIVE_ARCH=YES \
  -resultBundlePath "$output/CarGauge-ReleaseUpgrade.xcresult" \
  -only-testing:CarGaugeUITests/DashboardUITests/testReleaseUpgradeRetainsPreferences test
