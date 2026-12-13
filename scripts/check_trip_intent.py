"""Inspect the actual device product. Metadata is a build check, not an iOS grant."""
import json
from pathlib import Path
import sys
import zipfile


def check(package: Path) -> None:
    prefix = "Payload/CarGauge.app/Metadata.appintents/"
    with zipfile.ZipFile(package) as ipa:
        actions = json.loads(ipa.read(prefix + "extract.actionsdata"))["actions"]
        shortcuts = ipa.read(prefix + "root.ssu.yaml").decode()
    for name in ("ResumeTripIntent", "StartMonitoringIntent"):
        item = actions.get(name, {})
        if not (item.get("isDiscoverable") and item.get("openAppWhenRun") is False
                and item.get("isAuthPolExplicit") and item.get("authenticationPolicy") == 0
                and "com.apple.link.systemProtocol.SessionStarting" in item.get("systemProtocols", [])):
            raise ValueError(f"Missing or incompatible background action: {name}")
    if ("ResumeTripIntent" not in shortcuts or "OpenInstrumentsIntent" not in shortcuts
            or actions["ResumeTripIntent"]["title"]["key"] != "Возобновить поездку"):
        raise ValueError("Missing CarGauge App Shortcut metadata")
    print("VERIFIED: packaged App Shortcuts and discoverable LiveActivityIntent actions")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
