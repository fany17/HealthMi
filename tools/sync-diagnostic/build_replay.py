"""Build a local same-response Swift replay from a full HealthMi Git checkout."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from build import APP, HERE, methods

ROOT = APP.parent


def historic(revision, path):
    return subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=ROOT).decode()


def prepare(out):
    out.mkdir(parents=True, exist_ok=True)
    def emit(name, body):
        path = out / (name + ".swift")
        path.write_text(body, encoding="utf-8")
        return path

    parser = APP / "MiFitness/MiParser.swift"
    mapper = APP / "Health/TypeMapper.swift"
    models = APP / "MiFitness/MiModels.swift"
    code = "import Foundation\n"
    code += "enum MiParser {\n" + methods(parser, ["sleepSessions", "sleepWakeTime", "sleepStageName", "valueObject", "firstPositiveTime", "heartRateSamples", "recordDate"]) + "\n}\n"
    code += "extension TypeMapper {\n" + methods(mapper, ["sleepSamples", "stageValue", "heartRateSample"]) + "\n}\n"
    code += "enum Wire {\n" + methods(APP / "MiFitness/MiAPIClient.swift", ["makeItem", "dataString"]) + "\n}\n"
    oldparser = emit("OriginalParserSource", historic("37408d0", "HealthMi/MiFitness/MiParser.swift"))
    oldmapper = emit("OriginalMapperSource", historic("37408d0", "HealthMi/Health/TypeMapper.swift"))
    oldmodels = emit("HandoffModelsSource", historic("58e2e54", "HealthMi/MiFitness/MiModels.swift"))
    code += "enum ReleaseParser {\n" + methods(oldparser, ["sleepSessions", "sleepStageName", "valueObject", "firstInt"]) + "\n}\n"
    code += "extension TypeMapper {\n" + methods(oldmapper, ["sleepSamples"]).replace("func sleepSamples(", "func releaseSleepSamples(") + "\n}\n"
    code += "extension MiSleepSession {\n" + methods(oldmodels, ["reconciled"]).replace("func reconciled(", "func handoffReconciled(") + "\n}\n"
    # These lines are the actual pre-write App path. Fail the build if a new
    # implementation requires additional dependencies or changes its entry point.
    def pipeline(engine, name, handoff):
        block = engine.split("case .sleep:\n", 1)[1].split("return groupBySampleType(samples)", 1)[0]
        fetch, block = block.lstrip().split("\n", 1)
        if not fetch.startswith("let items = try await fetchSleepData("):
            raise ValueError("Review the sleep replay after a change to the app fetch path")
        if handoff:
            block = block.replace("MiSleepSession.reconciled", "MiSleepSession.handoffReconciled")
            block = block.replace("TypeMapper.sleepSamples", "TypeMapper.handoffSleepSamples")
        return f"func {name}(_ items: [MiItem], _ wakeWindow: ClosedRange<Date>) -> [HKCategorySample] {{\n{block}return samples\n}}\n"
    source = emit("HandoffMapperSource", historic("58e2e54", "HealthMi/Health/TypeMapper.swift"))
    code += "extension TypeMapper {\n" + methods(source, ["sleepSamples"]).replace("func sleepSamples(", "func handoffSleepSamples(") + "\n}\n"
    code += pipeline(historic("58e2e54", "HealthMi/Sync/SyncEngine.swift"), "handoffPhone", True)
    code += pipeline((APP / "Sync/SyncEngine.swift").read_text(encoding="utf-8"), "currentPhone", False)
    return [emit("ReplayMethods", code), models, APP / "MiFitness/MiRegion.swift",
            APP / "MiFitness/MiPagination.swift", HERE / "Diagnosis.swift", HERE / "SleepReplay.swift"]


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("output", type=Path)
    cli.add_argument("--sources", action="store_true", help="Emit the source list for a custom Swift toolchain")
    args = cli.parse_args()
    if args.sources:
        for path in prepare(args.output.resolve()):
            print(path)
    else:
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run([os.environ.get("SWIFTC", "swiftc"), "-parse-as-library", *prepare(Path(tmp)),
                            "-o", args.output], check=True)
