# 重現轉換與驗收

一般使用者只需要 [README](../README.md) 的安裝流程。以下步驟供維護者在 macOS 上重現數據。使用 Xcode、Swift、Python 3.13、CMake、Ninja 和 Apple Archive 命令列工具。輸出資料都放在新的工作目錄，先用 `git status --short --branch` 檢查原始碼，勿在個人模型目錄或執行中的遊戲執行破壞性測試。各節共用同一個 shell。

## 建立對照環境

```sh
set -eu
WORK="$(mktemp -d)"
export PYTHONDONTWRITEBYTECODE=1
mkdir "$WORK/tmp"
export TMPDIR="$WORK/tmp"
python3.13 -m venv "$WORK/venv"
. "$WORK/venv/bin/activate"
python3 -m pip install -r scripts/requirements.txt
python3 scripts/checkpoints.py "$WORK/weights"
git clone --depth 1 --branch v2613 https://github.com/nanomena/mikiri.git "$WORK/mikiri"
test "$(git -C "$WORK/mikiri" rev-parse HEAD)" = 5437f90729039208f87f6202024e7c02d82fdf59
cmake -S "$WORK/mikiri" -B "$WORK/build" -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build "$WORK/build" --parallel 6
otool -L "$WORK/build/libmikiri_c.dylib"
python3 scripts/projector.py "$WORK/mikiri" "$WORK/projection"
diff -qr Sources/CMiaiProjection/vendor "$WORK/projection"
```

下載工具會依 `scripts/release.json` 核對每個上游檔案，包含授權和檢查碼。轉換程式只讀取固定的 safetensors 權重和內嵌規格，不執行權重檔裡的程式。參考執行檔使用上游的 Accelerate 後端。

## 匯出

```sh
export MIAI_PROGRAMS="$WORK/programs"
python3 scripts/convert.py "$WORK/weights" "$MIAI_PROGRAMS/fp32"
python3 scripts/pack.py "$MIAI_PROGRAMS/fp32" "$WORK/unsigned" --revision 2
(cd "$WORK/unsigned" && shasum -a 256 -c SHA256SUMS)
```

`pack.py` 固定 ML package 內的識別碼和序列化順序，打包時排除時間和本機檔案屬性。它也會驗證版本、上游雜湊、投影契約及 115 個線性運算的精度。此步驟預設不簽署。只有維護者發布才需要 `--sign`，詳見[清單指南](CATALOG.md)。

重建三個封裝檔及清單後逐一比較位元組。簽章由公開快照取得，使用 SDK 驗證。檢查版本和產物的依據是 `scripts/release.json`，只用於離線轉換，不會連結到 SDK。

## 測試

完整驗收請取得 [models-2613 Release](https://github.com/Sunalamye/MiaiCoreML/releases/tag/models-2613) 的全部資產，包括簽章。`MIAI_DOWNLOADS` 應為絕對路徑。這兩份測試牌譜取自 [Naki 的回歸測試資料](https://github.com/Sunalamye/Naki/tree/ba9ac152dae21c36ab8cb91741cb3c8e04685404/NakiTests/Fixtures)，不會打包到 SDK。

```sh
export MIAI_DOWNLOADS="$WORK/downloads"
gh release download models-2613 --repo Sunalamye/MiaiCoreML --dir "$MIAI_DOWNLOADS"
(cd "$MIAI_DOWNLOADS" && shasum -a 256 -c SHA256SUMS)
for path in "$WORK/unsigned"/*.aar "$WORK/unsigned"/catalog.json
do
  cmp "$path" "$MIAI_DOWNLOADS/$(basename "$path")"
done
export MIAI_FIXTURES="$WORK/fixtures"
mkdir "$MIAI_FIXTURES"
for name in replay-20260803-020304.mjai.jsonl replay-sanma-20261009-164439.mjai.jsonl
do
  curl -qfsSL --proto '=https' --proto-redir '=https' \
    "https://raw.githubusercontent.com/Sunalamye/Naki/ba9ac152dae21c36ab8cb91741cb3c8e04685404/NakiTests/Fixtures/$name" \
    -o "$MIAI_FIXTURES/$name"
done
export MIAI_MODELS_DIR="$WORK/store" MIAI_SEED="$WORK/store"
export MIAI_NATIVE="$WORK/mikiri" MIAI_NATIVE_LIB="$WORK/build/libmikiri_c.dylib"
export MIAI_WEIGHTS="$WORK/weights" MIAI_REFERENCES="$WORK/reference"
mkdir "$WORK/test-home"
export CFFIXED_USER_HOME="$WORK/test-home"
swift build -c release --scratch-path "$WORK/sdk"
CLI="$WORK/sdk/release/miai"
"$CLI" refresh "$MIAI_DOWNLOADS"
for model in 3p 4p 4p-H
do
  "$CLI" install "$model" "$MIAI_DOWNLOADS"
done
"$CLI" list
python3 scripts/reference.py "$MIAI_NATIVE" "$MIAI_NATIVE_LIB" "$MIAI_WEIGHTS" "$MIAI_FIXTURES" "$MIAI_REFERENCES"
export MIAI_UPDATE_FIXTURE="$WORK/next.aar"
python3 scripts/update_fixture.py "$MIAI_DOWNLOADS" "$MIAI_UPDATE_FIXTURE"
swift test -c debug --scratch-path "$WORK/tests" -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete
swift test -c release --scratch-path "$WORK/tests" -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete
```

一般的 `swift test` 不會下載權重。沒有指定上述資料時，依賴檔案的整合測試會標為略過。測試用下一版只改動版本中繼資料，使用獨立暫時金鑰，不能發布。異變測試在臨時副本執行，要求乾淨基準先通過，異變產生斷言失敗，還原後基準再次通過。

## 下載、中斷和公開端點

```sh
swift build -c release --scratch-path "$WORK/http" -Xswiftc -DMIAI_LOOPBACK_TESTS
python3 scripts/test_download.py "$WORK/http/release/miai" "$MIAI_DOWNLOADS"
```

以上命令使用限定 127.0.0.1 的測試組態與暫存目錄，覆蓋清單斷線、篡改、錯誤簽章、轉址、短檔、超量、雜湊錯誤、並行安裝、SIGINT、SIGTERM、SIGKILL 復原和選擇性移除。正式建置不開啟此旗標。

公開端點採用 main 的簽署清單。模型 Release 的清單是發行時的歷史快照，請保留原檔供前面的離線測試與檔案校驗。以下步驟在獨立目錄準備目前的清單、簽章和授權。正式版工具會自行下載及驗簽，再比對清單與安裝結果。離線測試僅以 macOS sandbox 限制受測子程序的網路。

```sh
PUBLIC="$(mktemp -d "$WORK/public.XXXXXX")"
BASE="https://raw.githubusercontent.com/Sunalamye/MiaiCoreML/main/catalog"
curl -qfsSL --proto '=https' --retry 3 "$BASE/v1.json" -o "$PUBLIC/catalog.json"
curl -qfsSL --proto '=https' --retry 3 "$BASE/v1.sig" -o "$PUBLIC/v1.sig"
cp "$MIAI_DOWNLOADS/MODEL-LICENSE.txt" "$PUBLIC/"
python3 scripts/public_smoke.py "$CLI" "$PUBLIC" "$MIAI_FIXTURES"
```

此測試對應模型 2613 和當前的三個型號。若兩次請求之間清單換版，請在新的目錄重新取得成對的清單和簽章。簽章或版本不符時，請勿略過驗證。

## 異變測試與發布條件

先完成正常基準。每個 worker 使用私有副本，執行乾淨基準，逐項實體改寫後編譯、執行指定測試並還原，再驗一次正常基準。正式模式要求受驗程式與測試已在乾淨 Git commit。不要在異變測試期間更改這些檔案。

```sh
python3 -m unittest discover -s scripts/quality -v
python3 scripts/mutations.py "$WORK/qa" --release
python3 scripts/quality/results.py "$WORK/qa"
```

計分須有完整基準、每個指定測試的開始與結束、正確退出狀態及明確斷言。程序崩潰、逾時、編譯失敗、跳過、漏跑與僅拋出未處理錯誤都不能計為攔截。`QA_TIMEOUT` 標記優先於斷言。原始日誌只能保留在本機。驗收中斷後請用新的輸出目錄重跑。

MutantKit 1.4.0 的補充計畫已依原始位元組、修改位置、測試範圍和修改後的完整檔案雜湊核對。手寫變更與工具候選若修改後內容相同，只執行一次。使用相同版本工具可重新產生計畫並核對這版附帶的清單。

```sh
mutantkit plan --project-root "$PWD" --config scripts/quality/mutantkit.yml --output "$WORK/plan.json"
python3 scripts/quality/mutantkit.py . "$WORK/plan.json" scripts/quality/mutantkit.json
```

每一個等價判定都保留存活結果和獨立論證，見 [equivalent.json](../scripts/quality/equivalent.json)。只有檔案、前後 SHA-256、異變 ID 和指定測試全部相符，且新版原始日誌也顯示測試完整執行並通過時才採認。報告另列存活和等價數，兩者均不列入斷言攔截數。其餘存活項會讓發行驗收失敗。

每項測試的分組如下。

| 群組 | 驗證內容 |
| --- | --- |
| `projection` | 以原生 Mikiri 投影為對照，核對觀測格、持牌、合法遮罩和動作解碼 |
| `conversion` | 重新轉換單一變更的 MIL 圖，對照原生輸出、模型標記及受驗證的 K/V 輸出 |
| `artifact` | 權重來源、轉換前置、簽署、打包、拒絕髒目錄、競態、訊號、清理 |
| `http` | 真實本機 HTTP、下載上限與轉址、換版清單與簽章、CLI 中斷與退出碼 |
| `swift` | 述詞和狀態轉換、收據、修復、回放、環形歷史、CPU 回退、偏好和管理頁 |
| `naki` | 額外的宿主整合測試，包含引擎選擇、時序、建議、授權邊界和複盤 |

驗證 Naki 時，請使用發行版本對應的宿主原始碼與 `Package.resolved` 中確切的 SDK commit。本版 SDK 請取出 `v0.2.1`，不要停留在後續新增清單和報告的 commit。Naki 專案按 `Package.resolved` 取得三個套件。腳本檢查每個 checkout 的 commit 和工作樹，也核對 SDK 的 HEAD。它保留原本的遠端依賴設定，只在隔離副本中設定獨立的測試模型、偏好和鑰匙圈服務，使用錄影與合成事件。

```sh
APP=/path/to/Naki
export NAKI_QA_PACKAGES="$WORK/SourcePackages"
(
  unset CFFIXED_USER_HOME
  cd "$APP"
  xcodebuild -resolvePackageDependencies -project Naki.xcodeproj -scheme Naki \
    -onlyUsePackageVersionsFromResolvedFile -disablePackageRepositoryCache \
    -derivedDataPath "$WORK/ResolvedBuild" -clonedSourcePackagesDirPath "$NAKI_QA_PACKAGES"
)
python3 scripts/mutations.py "$WORK/with-host" --app "$APP" --release
```

如果前面已在 `$WORK/qa` 完成相同 SDK 的五組正式驗收，可單獨追加第六組。這兩種做法擇一。

```sh
MIAI_SDK_ROOT="$PWD" python3 "$APP/scripts/miai_mutations.py" "$WORK/qa/naki" --release
python3 scripts/quality/results.py "$WORK/qa" --app "$APP"
```

每個群組也可單獨執行 `python3 scripts/quality/swift_matrix.py "$WORK/one" --workers 3 --release` 等指令。調查單一異變時取代 `--release` 為 `--only '^storage-cache-version$'`。部分測試不算正式驗收。若各組分開執行，在 `$WORK/qa` 下使用表中的目錄名，再執行 `results.py`，包含 `naki` 時附加 `--app /path/to/Naki`。

- 目錄包含 `manifest.json`、`before-*.json`、`after-*.json`、每項異變的 `runs/<id>.json` 與原始日誌。先比對程式碼摘要、實際測試清單、結束碼與斷言，再以整份異變檔雜湊去重。彙總檔為 `sdk.jsonl` 或 `combined.jsonl`。
- 僅計入對應測試執行並產生預期失敗的案例。任何存活、等價待證、編譯錯誤、略過、崩潰、逾時或漏跑均阻擋發布。修改程式或測試後，從乾淨版本重跑。異變涵蓋列出的範圍，不能據此證明不存在其他缺陷。
- 基準與異變測試不需要維護者私鑰。簽署測試在獨立目錄建立臨時金鑰，報告不收錄金鑰、牌譜或模型檔。若使用 `CFFIXED_USER_HOME`，勿在該環境執行維護者簽署或發布命令。

## 量測

```sh
swift build -c release --package-path Benchmarks --scratch-path "$WORK/bench"
PROBE="$WORK/bench/release/MiaiBench"
python3 scripts/check_replay.py "$PROBE" "$MIAI_MODELS_DIR" "$WORK/reference" "$MIAI_FIXTURES"
python3 scripts/native_bench.py "$WORK/mikiri" "$WORK/build" "$WORK/weights" "$WORK/reference" "$WORK/native"
python3 scripts/measure.py "$PROBE" "$MIAI_MODELS_DIR" "$WORK/reference" "$WORK/times"
python3 scripts/profile_units.py "$PROBE" "$MIAI_MODELS_DIR" "$WORK/reference" "$WORK/traces"
python3 scripts/report.py "$WORK/reference" "$WORK/times" "$WORK/traces" "$WORK/native" "$WORK/report"
```

`Benchmarks` 是獨立的 SwiftPM 使用端，量測工具需 macOS 14.4 以上。裝置追蹤另需可用的 Instruments 和相關權限。實測使用 Xcode 27，其他版本可能更改匯出表格。找不到可歸屬的執行事件時，不應以配置或規劃代替實測。請勿同時執行其他重負載工作。確認結果和雜湊後，移除這次建立的暫存工作目錄。
