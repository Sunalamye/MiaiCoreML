#!/usr/bin/env python3
"""Summarize measured outputs and independent Instruments traces, without raw recordings."""
import argparse
from itertools import groupby
from pathlib import Path
import platform
import subprocess
import json
import numpy as np
from measure import CONFIGS, FIELDS
from checkpoints import MODELS, RELEASE


def load(path):
    return json.loads(path.read_bytes())


def timing(passes, count):
    if len(passes) != 2 or any(len(p["elapsedNS"]) != count for p in passes):
        raise ValueError("Expected exactly two complete measurements")
    ms = np.array([p["elapsedNS"] for p in passes], np.float64).ravel() / 1e6
    return dict(meanMs=round(float(ms.mean()), 4), p95Ms=round(float(np.percentile(ms, 95)), 4),
                peakMiB=round(max(p["peakBytes"] for p in passes)/(1 << 20), 2))


def generate(args):
    hardware = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip()
    info = dict(hardware=hardware, memoryGiB=int(subprocess.check_output(["sysctl", "-n", "hw.memsize"])) >> 30,
                os=platform.mac_ver()[0], xcode=subprocess.check_output(["xcodebuild", "-version"],
                                                                        text=True).splitlines()[0],
                mikiri=RELEASE["revision"], warmups=8, passes=2, tracedFramesIncludingWarmup=56)
    native = {}
    for variant in MODELS:
        sample = load(args.samples/f"{variant}.json")
        cases = sample["frames"]
        runs = [load(args.native/f"{variant}-{i}.json") for i in (0, 1)]
        native[variant] = dict(fixture=sample["fixture"], fixtureSHA256=sample["fixtureSHA256"],
                               frames=len(cases), decisions=sum(r["legal"] > 1 for r in cases),
                               maxHandFrames=1+max(r["pos"] for r in cases), **timing(runs, len(cases)))
    records = []
    for variant, precision, hardware in CONFIGS:
        key = f"{variant}-{precision}-{hardware}"
        passes = [load(args.measurements/f"{key}-{i}.json") for i in (0, 1)]
        first, second = passes
        if first["mismatchLines"] != second["mismatchLines"] or first["preferredOps"] != second["preferredOps"]:
            raise ValueError("Unstable top-1 agreement or plan for " + key)
        trace = load(args.traces/f"{key}.json")
        if not trace["observed"]:
            raise ValueError("Missing trace for " + key)
        err = {k: {m: max(p["errors"][k][m] for p in passes) for m in ("maxAbs", "meanAbs")} for k in FIELDS}
        record = dict(variant=variant, precision=precision, hardware=hardware, trace=trace,
                      plan=first["preferredOps"], decisions=first["decisions"], matching=first["matching"],
                      errors=err, mismatchLines=first["mismatchLines"], **timing(passes, native[variant]["frames"]))
        records.append(record)
    args.output.mkdir(exist_ok=False, parents=True)
    (args.output/"benchmarks.json").write_text(json.dumps(dict(environment=info, reference=native, results=records),
                                                         indent=2, sort_keys=True) + "\n")
    return info, native, records


def markdown(info, native, records):
    lines = [
        "# Miai 2613 在 M1 Max 的實測", "",
        f'{info["hardware"]}，{info["memoryGiB"]} GiB，macOS {info["os"]}，{info["xcode"]}。'
        "限這台機器與下列牌譜，未驗證其他 Mac、iPhone 或 iPad 的效能。",
        "", "## 如何閱讀", "",
        "- 每個配置各開兩次新程序，第二輪反向執行。每次先暖機 8 步，再從牌局開頭重設歷史。"
        "平均和 P95 合併兩輪的單步時間，峰值取兩個程序較大的實體記憶體用量。",
        "- Core ML 計時涵蓋 Swift 輸入驗證、推論、輸出複製檢查及歷史提交。"
        "原生計時涵蓋 Mikiri C API 的完整推論，重用輸出緩衝區。"
        "兩者都排除解析、下載、編譯、載入、牌局重設及評比。記憶體包含載入，未計入外部系統服務。",
        "- 首選一致只計至少有兩個合法動作的決策點，重複執行不重複計票。"
        "機率與危險度列出對原生版本所有步驟、所有對應輸出元素的最大絕對誤差，以百分點顯示。",
        "- 硬體欄是另外一次 Instruments 追蹤，含 8 步暖機和前 48 步。"
        "CPU 依目標程序的 BNNS 執行堆疊，GPU 依 MPSGraph 編碼和已完成的 Metal 指令，"
        "ANE 依目標程序的神經網路評估完成事件。只列觀察到的推論工作，不含一般 CPU 排程。"
        "測量時禁用套件自身的 CPU 回退。Core ML 仍會在允許的硬體中選擇。",
        "- [原始數據摘要](benchmarks.json)包含每組實測事件數、MLComputePlan 偏好、"
        "每個輸出頭的誤差、牌譜雜湊和來源版本。運算規劃與觀測分開記錄。"
    ]
    for variant, group in groupby(records, key=lambda x: x["variant"]):
        baseline = native[variant]
        lines.extend(["", f"## {variant}", "",
                      f'{baseline["frames"]} 步，{baseline["decisions"]} 次多選決策，'
                      f'最長一局 {baseline["maxHandFrames"]} 步。', "",
                      "| 精度 | 設定 | 觀察到的硬體 | 首選一致 | 機率差 (pp) | 危險度差 (pp) | 平均 ms | P95 ms | 峰值 MiB |",
                      "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |",
                      f'| 原生 | Accelerate | CPU | 基準 | — | — | {baseline["meanMs"]:.2f} | '
                      f'{baseline["p95Ms"]:.2f} | {baseline["peakMiB"]:.1f} |'])
        for row in group:
            p = "FP32" if row["precision"] == "fp32" else "混合 FP16"
            devices = " + ".join(row["trace"]["observed"])
            lines.append(f'| {p} | {row["hardware"]} | {devices} | {row["matching"]}/{row["decisions"]} | '
                         f'{row["errors"]["policy"]["maxAbs"]*100:.4f} | '
                         f'{row["errors"]["danger"]["maxAbs"]*100:.4f} | {row["meanMs"]:.2f} | '
                         f'{row["p95Ms"]:.2f} | {row["peakMiB"]:.1f} |')
    lines.extend(["", "## 範圍", "",
                  "使用兩份去識別化的回歸牌譜。四麻 A 與 H 共用同一份四人牌譜，三麻用另一份。"
                  "保留錄製時的事件順序，將三麻拔北標記轉為 kita。歷史資料缺少的起手摸牌事件沒有補造。"
                  "這項比對用於檢查轉換的一致性，無法推估其他牌譜的錯誤率、牌力或勝率。",
                  "", "重現步驟見[驗收指南](../docs/VALIDATION.md)。"])
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("samples", "measurements", "traces", "native", "output"):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    result = generate(args)
    (args.output/"benchmarks.md").write_text(markdown(*result))
