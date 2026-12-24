#!/usr/bin/env bash
# Called with the unmodified build 28 Swift package and the candidate, both built.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
for revision in 28 30; do
    module=".build/debug"
    mode=read
    if [[ "$revision" == 28 ]]; then module="$1/.build/debug"; mode=write; fi
    swiftc -parse-as-library -swift-version 6 -I "$module/Modules" -I Sources/CSQLite \
      Tests/BackgroundTrace/Upgrade28.swift "$module"/CarGaugeCore.build/*.swift.o -o "$tmp/upgrade-$revision"
    "$tmp/upgrade-$revision" "$mode" "$tmp"
    python3 - "$tmp/History.sqlite3" > "$tmp/$revision.snapshot" <<'PY'
import sqlite3,sys
with sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True) as db:
    assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
    assert db.execute("PRAGMA foreign_key_check").fetchall() == []
    assert db.execute("PRAGMA user_version").fetchone() == (2,)
    for name in ("reading","frame","gap","trip","diagnostic_receipt","maintenance_attachment","operating_price"):
        assert db.execute(f'SELECT count(*) FROM "{name}"').fetchone()[0] > 0, name
    for name, in db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"):
        print(name, sorted(map(repr, db.execute('SELECT * FROM "' + name.replace('"','""') + '"'))))
PY
done
cmp "$tmp/28.snapshot" "$tmp/30.snapshot"
echo "PASS SQLite logical equality across $(wc -l < "$tmp/30.snapshot") tables, integrity and foreign keys"
