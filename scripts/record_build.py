#!/usr/bin/env python3
"""Write a release receipt from the checked-out and validated IPA."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
from zipfile import ZipFile


def output(*command):
    return subprocess.check_output(command, text=True).strip()


def file_hash(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    ipa, runtime = Path(sys.argv[1]), sys.argv[2]
    sha = output("git", "rev-parse", "HEAD")
    if os.environ.get("GITHUB_SHA", sha) != sha or output("git", "status", "--porcelain", "--untracked-files=no"):
        raise RuntimeError("Build receipt requires the checked-out CI SHA and clean tracked files")
    with ZipFile(ipa) as archive:
        info = plistlib.loads(archive.read("Payload/CarGauge.app/Info.plist"))
        extension = plistlib.loads(archive.read("Payload/CarGauge.app/PlugIns/CarGaugeWidgets.appex/Info.plist"))
    values = {
        "schemaVersion": 1,
        "commit": sha,
        "workflowRun": os.environ.get("GITHUB_RUN_ID"),
        "workflowAttempt": os.environ.get("GITHUB_RUN_ATTEMPT"),
        "configuration": "Release",
        "signedForInstallation": False,
        "ipaSHA256": file_hash(ipa),
        "ipaSize": ipa.stat().st_size,
        "marketingVersion": info["CFBundleShortVersionString"],
        "buildVersion": info["CFBundleVersion"],
        "minimumIOS": info["MinimumOSVersion"],
        "bundleIDs": [info["CFBundleIdentifier"], extension["CFBundleIdentifier"]],
        "xcode": output("xcodebuild", "-version"),
        "iosSDK": output("xcrun", "--sdk", "iphoneos", "--show-sdk-version"),
        "xcodegen": output("xcodegen", "--version"),
        "swift": output("xcrun", "swift", "--version"),
        "macOS": output("sw_vers", "-productVersion"),
        "simulatorRuntime": runtime,
        "sourceFileSHA256": {path: file_hash(path) for path in (
            "project.yml", "Package.swift", "scripts/package_ipa.py", "scripts/ci-ios.sh")},
    }
    ipa.with_name("CarGauge-build.json").write_text(json.dumps(values, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
