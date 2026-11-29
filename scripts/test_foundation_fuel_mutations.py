"""Run high-risk mutation regressions against a committed CarGauge snapshot."""
import argparse
import io
from pathlib import Path
import subprocess
import tarfile
from tempfile import TemporaryDirectory


MUTATIONS = (
    (
        "stale-lambda-becomes-stoichiometric",
        "FuelModel.swift",
        "if shouldUseLambda {",
        "if shouldUseLambda && lambdaSample?.isFresh(at: now, within: 12) == true {",
        "changedLoadAndLossOfKnownLambdaRequireFreshEvidence",
    ),
    (
        "bridge-an-unsupported-fuel-gap",
        "TripRecording.swift",
        "return [clip(sampleA, expiryA), clip(sampleB, expiryB)].compactMap { $0 }",
        "return [clip(sampleA, expiryB)].compactMap { $0 }",
        "partialFuelUsesOnlyTheWindowSupportedByEarlyAndLateSamples",
    ),
    (
        "calibrate-incomplete-coverage",
        "TelemetryArchive.swift",
        "abs(coverage.fuel - coverage.engine) < 0.000_001",
        "coverage.fuel / coverage.engine >= 0.90",
        "calibrationRejectsNinetyAndNinetyFivePercentAndInvalidatesSavedRevisions",
    ),
)


def swift_test(swift, root, test, log):
    with log.open("wb") as output:
        return subprocess.run(
            [swift, "test", "--jobs", "4", "--filter", test],
            cwd=root, stdout=output, stderr=subprocess.STDOUT, check=False,
        ).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--commit", default="HEAD")
    parser.add_argument("--swift", default="swift")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    snapshot = subprocess.check_output(
        ["git", "archive", args.commit, "Package.swift", "Sources", "Tests"], cwd=args.repository,
    )
    with TemporaryDirectory(prefix="cargauge-fuel-mutations-", dir=args.output) as path:
        root = Path(path)
        with tarfile.open(fileobj=io.BytesIO(snapshot)) as archive:
            archive.extractall(root, filter="data")
        baseline = args.output / "baseline.log"
        tests = "|".join(item[-1] for item in MUTATIONS)
        if swift_test(args.swift, root, tests, baseline) or "with 3 tests" not in baseline.read_text():
            raise SystemExit(f"Baseline did not execute and pass all three selected tests: {baseline}")
        print("mutation\tresult\texit\tkilling-test", flush=True)
        for name, filename, original, replacement, test in MUTATIONS:
            target = root / "Sources" / "CarGaugeCore" / filename
            source = target.read_text()
            if source.count(original) != 1:
                raise SystemExit(f"{name}: mutation target changed")
            log = args.output / f"{name}.log"
            try:
                target.write_text(source.replace(original, replacement))
                status = swift_test(args.swift, root, test, log)
            finally:
                target.write_text(source)
            killed = status == 1 and f"✘ Test {test}() failed" in log.read_text()
            print(f"{name}\t{'KILLED' if killed else 'INCONCLUSIVE'}\t{status}\t{test}", flush=True)
            if not killed:
                raise SystemExit(f"No matching assertion failure: {log}")


if __name__ == "__main__":
    main()
