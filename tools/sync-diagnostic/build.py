#!/usr/bin/env python3
"""Build the read-only Mac tool using the parser and mapping methods in this checkout."""
import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / "HealthMi"


def methods(path, names):
    source = path.read_text()
    result = []
    for name in names:
        # These types declare methods at one indentation level. Fail at build time
        # if a method disappears or is overloaded rather than silently using a copy.
        expr = rf"^    (?:private )?static func {name}\(.*?^    \}}$"
        matches = re.findall(expr, source, re.MULTILINE | re.DOTALL)
        if len(matches) != 1:
            raise ValueError(f"Expected exactly one {path.name} method named {name}")
        result.append(matches[0].replace("private static func", "static func", 1))
    return "\n".join(result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--target", help="Mac target triple, e.g. arm64-apple-macos12.0")
    parser.add_argument("--core-test", action="store_true", help="Build offline core checks without WebKit or network code")
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temp:
        generated = Path(temp) / "ProductionMethods.swift"
        parsers = methods(APP / "MiFitness/MiParser.swift", (
            "sleepSessions", "sleepStageName", "heartRateSamples", "valueObject", "firstInt", "recordDate"))
        mappers = methods(APP / "Health/TypeMapper.swift", ("heartRateSample", "sleepSamples", "stageValue"))
        wire = methods(APP / "MiFitness/MiAPIClient.swift", ("makeItem", "dataString"))
        generated.write_text(f"import Foundation\nenum MiParser {{\n{parsers}\n}}\nextension TypeMapper {{\n{mappers}\n}}\nenum Wire {{\n{wire}\n}}\n")
        files = [generated, APP / "MiFitness/MiModels.swift", APP / "MiFitness/MiRegion.swift",
                 APP / "MiFitness/MiPagination.swift", HERE / "Diagnosis.swift", HERE / "Export.swift", HERE / "Checks.swift"]
        flags = ["-swift-version", "5", "-O", "-whole-module-optimization", "-parse-as-library"]
        if args.core_test:
            flags.append("-DCORE_CHECK")
        else:
            files += [APP / "MiFitness/MiCrypto.swift", HERE / "Cloud.swift", HERE / "Login.swift", HERE / "Main.swift", HERE / "TransportCheck.swift"]
            # WebKit helpers can identify the host even when the CLI is opened
            # from Terminal, outside an .app bundle.
            info = Path(temp) / "Info.plist"
            info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.healthmi.readonlydiagnostic",
                                             "CFBundleName": "HealthMi Read-Only Diagnostic",
                                             "CFBundleVersion": "1", "LSMinimumSystemVersion": "12.0"}))
            flags += ["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", str(info)]
        if args.target:
            flags += ["-target", args.target]
        subprocess.run([os.environ.get("SWIFTC", "swiftc"), *flags, *map(str, files),
                        "-o", str(args.output)], check=True)


if __name__ == "__main__":
    main()
