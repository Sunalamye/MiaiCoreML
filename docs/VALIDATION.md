# 重現轉換與驗收

一般使用者只需要 [README](../README.md) 的安裝流程。以下步驟供維護者在 macOS 上重現數據。使用 Xcode、Swift、Python 3.13、CMake、Ninja 和 Apple Archive 命令列工具。輸出資料都放在新的工作目錄，先用 `git status --short --branch` 檢查原始碼。

## 建立對照環境

```sh
set -eu
WORK="$(mktemp -d)"
export PYTHONDONTWRITEBYTECODE=1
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
python3 scripts/convert.py "$WORK/weights" "$WORK/programs/fp32" --precision fp32
python3 scripts/convert.py "$WORK/weights" "$WORK/programs/mixed" --precision mixed
python3 scripts/pack.py "$WORK/programs" "$WORK/unsigned" --revision 1
(cd "$WORK/unsigned" && shasum -a 256 -c SHA256SUMS)
```

`pack.py` 固定 ML package 內的識別碼和序列化順序，打包時排除時間和本機檔案屬性。它也會驗證版本、上游雜湊、投影契約及 115 個線性運算的精度。此步驟預設不簽署。只有維護者發布才需要 `--sign`，詳見[清單指南](CATALOG.md)。

本次在相同工具鏈重複執行時比對六個壓縮檔及清單的位元組。簽章請使用 SDK 驗簽，兩次合法簽章的檔案內容可能不同。

## 測試

完整驗收請取得 [models-2613 Release](https://github.com/Sunalamye/MiaiCoreML/releases/tag/models-2613) 的全部資產，包括簽章。`MIAI_DOWNLOADS` 應為絕對路徑。這兩份測試牌譜取自 [Naki 的回歸測試資料](https://github.com/Sunalamye/Naki/tree/ba9ac152dae21c36ab8cb91741cb3c8e04685404/NakiTests/Fixtures)，不會打包到 SDK。

```sh
export MIAI_DOWNLOADS="$WORK/downloads"
gh release download models-2613 --repo Sunalamye/MiaiCoreML --dir "$MIAI_DOWNLOADS"
(cd "$MIAI_DOWNLOADS" && shasum -a 256 -c SHA256SUMS)
export MIAI_FIXTURES="$WORK/fixtures"
mkdir "$MIAI_FIXTURES"
for name in replay-20260803-020304.mjai.jsonl replay-sanma-20261009-164439.mjai.jsonl
do
  curl -qfsSL --proto '=https' --proto-redir '=https' \
    "https://raw.githubusercontent.com/Sunalamye/Naki/ba9ac152dae21c36ab8cb91741cb3c8e04685404/NakiTests/Fixtures/$name" \
    -o "$MIAI_FIXTURES/$name"
done
export MIAI_MODELS_DIR="$WORK/store"
swift build -c release --scratch-path "$WORK/sdk"
CLI="$WORK/sdk/release/miai"
"$CLI" refresh "$MIAI_DOWNLOADS"
export MIAI_UPDATE_FIXTURE="$WORK/next.aar"
python3 scripts/update_fixture.py "$MIAI_DOWNLOADS" "$MIAI_UPDATE_FIXTURE"
swift test -c debug --scratch-path "$WORK/tests" -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete
swift test -c release --scratch-path "$WORK/tests" -Xswiftc -warnings-as-errors -Xswiftc -strict-concurrency=complete
python3 scripts/mutations.py
```

一般的 `swift test` 不會下載權重。沒有指定上述資料時，依賴檔案的整合測試會標為略過。測試用下一版只改動版本中繼資料，使用獨立暫時金鑰，不能發布。異變測試在臨時副本執行，要求乾淨基準先通過，異變產生斷言失敗，還原後基準再次通過。

## 下載、中斷和公開端點

```sh
swift build -c release --scratch-path "$WORK/http" -Xswiftc -DMIAI_LOOPBACK_TESTS
python3 scripts/test_download.py "$WORK/http/release/miai" "$MIAI_DOWNLOADS"
python3 scripts/public_smoke.py "$CLI" "$MIAI_DOWNLOADS" "$MIAI_FIXTURES/replay-20260803-020304.mjai.jsonl"
```

第一項使用限定 127.0.0.1 的測試組態與暫存 store，覆蓋清單斷線、篡改、錯誤簽章、轉址、短檔、超量、雜湊錯誤、並行安裝、SIGINT、SIGTERM、SIGKILL 復原和選擇性移除。正式建置不開啟此旗標。第二項使用一般 Release 程式、公開端點和全新的資料夾，透過 macOS sandbox 只限制受測子程序的網路。此驗收適用於目前完整清單仍對應該快照時。

## 量測

```sh
for model in 3p 4p 4p-H
do
  for precision in fp32 mixed
  do
    "$CLI" install "$model" "$MIAI_DOWNLOADS" --precision "$precision"
  done
done
swift build -c release --package-path Benchmarks --scratch-path "$WORK/bench"
PROBE="$WORK/bench/release/MiaiBench"
python3 scripts/reference.py "$WORK/mikiri" "$WORK/build/libmikiri_c.dylib" "$WORK/weights" "$MIAI_FIXTURES" "$WORK/reference"
python3 scripts/check_replay.py "$PROBE" "$MIAI_MODELS_DIR" "$WORK/reference" "$MIAI_FIXTURES"
python3 scripts/native_bench.py "$WORK/mikiri" "$WORK/build" "$WORK/weights" "$WORK/reference" "$WORK/native"
python3 scripts/measure.py "$PROBE" "$MIAI_MODELS_DIR" "$WORK/reference" "$WORK/times"
python3 scripts/profile_units.py "$PROBE" "$MIAI_MODELS_DIR" "$WORK/reference" "$WORK/traces"
python3 scripts/report.py "$WORK/reference" "$WORK/times" "$WORK/traces" "$WORK/native" "$WORK/report"
```

`Benchmarks` 是獨立的 SwiftPM 使用端，量測工具需 macOS 14.4 以上。裝置追蹤另需可用的 Instruments 和相關權限。實測使用 Xcode 27，其他版本可能更改匯出表格。找不到可歸屬的執行事件時，不應以配置或規劃代替實測。請勿同時執行其他重負載工作。確認結果和雜湊後，移除這次建立的暫存工作目錄。
