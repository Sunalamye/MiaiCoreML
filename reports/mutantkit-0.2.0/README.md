# MutantKit 補充驗收

使用 [MutantKit 1.4.0](https://github.com/juntaki/mutantkit/releases/tag/v1.4.0) 產生 Swift 異變。每次只改一處，由兩個專案的隔離執行器重建並執行指定 XCTest。保留原本的狀態轉換測試。這次驗證工具能否找出漏測條件，沒有做執行速度比較。

| 受測檔案 | 候選 | 原測試檢出 | 補測後檢出 | 與正式矩陣相同 | 額外修改 |
| --- | ---: | ---: | ---: | ---: | ---: |
| MiaiCoreML 的 `ModelInfo.swift` | 29 | 27 | 29 | 20 | 9 |
| Naki 的 `AutoPlayCountdown.swift` | 7 | 7 | 7 | 2 | 5 |

[逐筆結果](results.jsonl) 記錄修改位置、完整檔案 SHA-256、重複項目 ID、斷言和日誌摘要。用修改後的完整位元組比對[正式驗收](../validation-0.2.0.md)，14 份額外修改不計入原有的 1,283 項。不同修改可能驗到相同邏輯。最初抽測的 3 個 SDK 修改及 7 個倒數修改，均以最終提交重新執行。

## 原測試遺漏的條件

- 網址上限由 `<= 512` 改成 `< 512` 時，合法的 512 位元組網址被拒絕。補測 511、512、513 位元組，確認簽署清單的邊界和拒絕後的快取。
- 將 `resolvingAgainstBaseURL` 設為 `true` 時，相對網址能借用基底網址的網域。補測相同路徑的絕對網址與帶基底的相對網址，驗證來源物件本身必須含有協定與主機。

兩個修改在未補測時都能通過。加入 [SourceBoundaryTests.swift](../../Tests/MiaiCoreMLTests/SourceBoundaryTests.swift) 後，兩者都由新增斷言檢出。SDK 發行版的程式、測試、標籤和 905 項原始紀錄維持原樣。新增測試只放入受驗副本，另以更新後的測試集在 Debug、Release 各通過 55 項 XCTest。

## 重現

在 Apple 晶片的 Mac 上安裝相同版本的 MutantKit。先依[驗收指南](../../docs/VALIDATION.md)準備已安裝三個模型的隔離測試目錄 `MIAI_SEED`，以及符合 Naki 鎖檔的 Xcode `NAKI_QA_PACKAGES`。在本資料夾執行以下命令，結果會保存在新建的工作目錄。

```sh
set -eu
REPORT="$PWD"
WORK="$(mktemp -d)"
echo "$WORK"
SDK="$WORK/MiaiCoreML"
APP="$WORK/Naki"
git clone --quiet --branch v0.2.0 https://github.com/Sunalamye/MiaiCoreML.git "$SDK"
git clone --quiet --branch v2.22.0 https://github.com/Sunalamye/Naki.git "$APP"
mutantkit plan --project-root "$SDK" --config "$REPORT/sdk.yml" --output "$WORK/sdk.json"
mutantkit plan --project-root "$APP" --config "$REPORT/naki.yml" --output "$WORK/naki.json"

# 原有測試應出現兩筆存活。檢查原因後再執行完整補測。
code=0
python3 -B run-plan.py swift "$WORK/sdk.json" "$WORK/first" --sdk "$SDK" || code=$?
test "$code" -eq 2
python3 - "$WORK/first" <<'PY'
from pathlib import Path
import json, sys
root = Path(sys.argv[1])
runs = [json.loads(p.read_bytes()) for p in (root / "runs").glob("*.json")]
assert json.loads((root / "summary.json").read_bytes())["counts"] == {"detected": 27, "survived": 2}
assert {r["id"] for r in runs if r["status"] == "survived"} == {"mut_7a788945b6f5c946", "mut_deb47b75c6dc6691"}
PY

python3 -B run-plan.py swift "$WORK/sdk.json" "$WORK/verified" --sdk "$SDK" \
    --boundaries "$REPORT/../../Tests/MiaiCoreMLTests/SourceBoundaryTests.swift"
python3 -B run-plan.py naki "$WORK/naki.json" "$WORK/host" --sdk "$SDK" --app "$APP"
```

`run-plan.py` 僅接受上述提交、完整計畫和已驗證的測試檔。先核對 UTF-8 範圍與原檔，再以單一 worker 在私有副本執行。Naki 另外使用獨立的偏好、模型和鑰匙圈識別。請讓宿主測試逐批執行，避免同時使用相同的應用程式識別。

比對前後正常基準、每個案例的開始和結束、失敗位置與日誌雜湊。編譯失敗、跳過、測試逾時及程序中止均不計為檢出。`postSuiteMessage` 標記測試結束後 macOS 在程序退出時記錄的訊息。檢出依據為測試期間的具名失敗，重跑時日誌雜湊與時間可能不同。
