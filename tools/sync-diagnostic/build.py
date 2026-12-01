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
FITNESS = APP / "MiFitness"


def methods(path, names):
    source = path.read_text(encoding="utf-8")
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


def iphone_pull_sources(temp):
    # Inject only the ephemeral test transport and fixture session. The App's
    # query, response decoding, pagination and checkpoint methods run unchanged.
    source = (FITNESS / "MiAPIClient.swift").read_text()
    marker = "    init(region:"
    if source.count(marker) != 1:
        raise ValueError("Review the App transport fixture after MiAPIClient initializer changes")
    fixture_init = """    init(fixtureSession: URLSession, fixtureCookie: String) {
        self.region = .cn
        self.session = fixtureSession
        self.pageDelay = 0
        self.state = MiSessionState(ssecurity: Array(FixtureProtocol.secret), cookies: fixtureCookie)
    }

"""
    api = temp / "MiAPIClient.swift"
    api.write_text(source.replace(marker, fixture_init + marker, 1))
    type_source = (APP / "Sync/SyncStateStore.swift").read_text()
    enum_header = "enum SyncDataType:"
    data_type = temp / "SyncDataType.swift"
    data_type.write_text(enum_header + type_source.split(enum_header, 1)[1].split("/// 每类数据的同步游标", 1)[0])
    return [api, data_type, HERE / "AppPullCheck.swift", HERE / "FixtureProtocol.swift", APP / "Support/AppLog.swift",
            *(FITNESS / name for name in ("MiModels.swift", "MiParser.swift", "MiRegion.swift", "MiPagination.swift", "MiCrypto.swift", "MiSession.swift", "MiWebLogin.swift")),
            *(APP / "Sync" / name for name in ("SyncDateRange.swift", "SyncRunMetrics.swift", "BackfillRunner.swift", "BackfillProgressStore.swift", "SleepPull.swift"))]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--target", help="Mac target triple, e.g. arm64-apple-macos12.0")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--core-test", action="store_true", help="Build offline core checks without WebKit or network code")
    mode.add_argument("--iphone-pull-test", action="store_true", help="Build the offline checks for the iPhone App pull path")
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temp:
        temp = Path(temp)
        flags = ["-swift-version", "5", "-O", "-whole-module-optimization", "-parse-as-library"]
        if args.target:
            flags += ["-target", args.target]
        if args.iphone_pull_test:
            subprocess.run([os.environ.get("SWIFTC", "swiftc"), *flags, *map(str, iphone_pull_sources(temp)),
                            "-o", str(args.output)], check=True)
            return
        generated = temp / "ProductionMethods.swift"
        parsers = methods(APP / "MiFitness/MiParser.swift", (
            "sleepSessions", "sleepWakeTime", "sleepStageName", "heartRateSamples", "valueObject", "firstPositiveTime", "recordDate"))
        mappers = methods(APP / "Health/TypeMapper.swift", ("heartRateSample", "sleepSamples", "stageValue"))
        wire = methods(APP / "MiFitness/MiAPIClient.swift", ("makeItem", "dataString"))
        generated.write_text(f"import Foundation\nenum MiParser {{\n{parsers}\n}}\nextension TypeMapper {{\n{mappers}\n}}\nenum Wire {{\n{wire}\n}}\n")
        files = [generated, APP / "MiFitness/MiModels.swift", APP / "MiFitness/MiRegion.swift",
                 APP / "MiFitness/MiPagination.swift", HERE / "Diagnosis.swift", HERE / "Export.swift", HERE / "Checks.swift"]
        if args.core_test:
            flags.append("-DCORE_CHECK")
        else:
            files += [APP / "MiFitness/MiCrypto.swift", APP / "MiFitness/MiWebLogin.swift",
                      HERE / "Cloud.swift", HERE / "Login.swift", HERE / "SessionCache.swift", HERE / "Main.swift",
                      HERE / "TransportCheck.swift", HERE / "FixtureProtocol.swift"]
            # WebKit helpers can identify the host even when the CLI is opened
            # from Terminal, outside an .app bundle.
            info = temp / "Info.plist"
            info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.healthmi.readonlydiagnostic",
                                             "CFBundleName": "HealthMi Read-Only Diagnostic",
                                             "CFBundleVersion": "1", "LSMinimumSystemVersion": "12.0"}))
            flags += ["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", str(info)]
        subprocess.run([os.environ.get("SWIFTC", "swiftc"), *flags, *map(str, files),
                        "-o", str(args.output)], check=True)


if __name__ == "__main__":
    main()
