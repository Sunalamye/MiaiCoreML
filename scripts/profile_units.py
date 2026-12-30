#!/usr/bin/env python3
"""Profile a short separate run. Keep per-process counts only, never publish raw traces."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import xml.etree.ElementTree as ET

from measure import CONFIGS

OPTIONS = {
    "Time Profiler": {"contextSwitchSampling": False, "highFrequencySampling": False,
                      "recordKernelStacks": False, "recordWaitingThreads": False},
    "os_log": {"recordAllProcessesInSingleProcessMode": False},
    "os_signpost": {"dynamicTracingEnabledSubsystems": ["com.apple.coreml", "com.apple.coreai",
                                                        "com.apple.ODIE", "com.apple.e5rt"],
                    "recordAllProcessesInSingleProcessMode": False},
}
SCHEMAS = ("os-signpost", "ane-hw-intervals", "time-profile", "metal-command-buffer-completed",
           "metal-application-command-buffer-submissions")


def record(exe, store, reference, variant, precision, hardware, temp):
    options = temp/"options.json"
    options.write_text(json.dumps(OPTIONS))
    trace = temp/"units.trace"
    out = temp/"probe.json"

    def xc(*args):
        with (temp/"xctrace.log").open("ab") as log:
            subprocess.run(["xcrun", "xctrace", *args], check=True, cwd=temp, stdout=log,
                           stderr=subprocess.STDOUT, timeout=100)

    xc("record", "--no-prompt", "--template", "Logging", "--instrument", "Time Profiler",
       "--instrument", "Core ML", "--instrument", "Metal Application", "--instrument", "Neural Engine",
       "--recording-options", options, "--time-limit", "45s", "--output", trace,
       "--launch", "--", exe, store, variant, precision, hardware,
       reference / (variant + ".in"), out, "trace")
    data = json.loads(out.read_bytes())
    if data["configuration"] != hardware or data["frames"] != 48:
        raise ValueError("Incomplete hardware trace")
    xc("export", "--input", trace, "--toc", "--output", temp/"toc.xml")
    where = " or ".join(f'@schema="{s}"' for s in SCHEMAS)
    xc("export", "--input", trace, "--xpath", f'/trace-toc/run[@number="1"]/data/table[{where}]',
       "--output", temp/"units.xml")


def summarize(folder):
    toc = ET.parse(folder/"toc.xml")
    process = toc.find(".//target/process")
    if process.get("return-exit-status") != "0":
        raise ValueError("Profiled process did not exit successfully")
    name = process.get("name") + " (" + process.get("pid") + ")"
    schemas = [s.get("schema") for s in toc.iter("table")]
    xml = ET.parse(folder/"units.xml")
    ids = {e.get("id"): e for e in xml.iter() if e.get("id")}

    def resolve(node):
        return ids.get(node.get("ref"), node) if node is not None else None

    def belongs(row):
        owner = resolve(row.find("process"))
        return owner is not None and owner.get("fmt") == name

    def executes_bnns(stack):
        stack = resolve(stack)
        if stack is None:
            return False
        if stack.tag == "frame":
            label = stack.get("name", "")
            return "BNNSGraphContextExecute" in label or ("BnnsCpuInferenceOperation" in label and
                                                         "ExecuteSync" in label)
        return any(executes_bnns(child) for child in stack)

    submitted, completed = set(), set()
    counters = Counter()
    cpu = 0
    for table in xml.iter("node"):
        index = int(re.search(r"table\[(\d+)\]", table.get("xpath"))[1]) - 1
        kind = schemas[index]
        events = Counter()
        for row in table.iter("row"):
            if kind == "metal-command-buffer-completed":
                completed.add(resolve(row.find("metal-command-buffer-id")).text)
                continue
            if not belongs(row):
                continue
            if kind == "metal-application-command-buffer-submissions":
                submitted.add(resolve(row.find("metal-command-buffer-id")).text)
            elif kind == "time-profile" and executes_bnns(row.find("tagged-backtrace")):
                cpu += 1
            elif kind == "os-signpost" and resolve(row.find("event-type")).text == "End":
                events[resolve(row.find("signpost-name")).text] += 1
        # Some Xcode instruments expose overlapping signpost tables.
        counters |= events
    stats = json.loads((folder/"probe.json").read_bytes())
    result = dict(cpuBNNSSamples=cpu, metalCompleted=len(submitted & completed),
                  mpsEncodes=counters["MPSGraph_Encode"], aneEvaluations=counters["_ANEF_MODEL_EVALUATE"],
                  neuralPeakBytes=stats["peakNeuralBytes"])
    units = []
    if cpu:
        units.append("CPU")
    if result["metalCompleted"] > 0 and result["mpsEncodes"] > 0:
        units.append("GPU")
    if result["aneEvaluations"] > 0:
        units.append("ANE")
    result["observed"] = units
    return result


def profile(args):
    args.output.mkdir(parents=True, exist_ok=False)
    for variant, precision, hardware in CONFIGS:
        key = f"{variant}-{precision}-{hardware}"
        with TemporaryDirectory() as tmp:
            directory = Path(tmp)
            record(args.executable.resolve(), args.store.resolve(), args.samples.resolve(),
                   variant, precision, hardware, directory)
            counts = summarize(directory)
            if not counts["observed"]:
                raise RuntimeError("No attributable hardware activity for " + key)
            (args.output/f"{key}.json").write_text(json.dumps(counts, indent=2))
            print(key, counts, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("executable", "store", "samples", "output"):
        parser.add_argument(name, type=Path)
    profile(parser.parse_args())
