# MiaiCoreML

用 Swift 和 Core ML 在本機複盤立直麻將。支援三麻、四麻與四麻 H，提供 SwiftUI 模型管理頁、完整 MJAI 牌譜分析，以及可獨立使用的推論介面。

[Swift 套件 v0.1.0](https://github.com/Sunalamye/MiaiCoreML/releases/tag/v0.1.0) · [模型下載](https://github.com/Sunalamye/MiaiCoreML/releases/tag/models-2613) · [M1 Max 實測](reports/benchmarks.md) · [發布模型](docs/CATALOG.md)

**安裝套件不會下載模型。** App 開啟模型管理頁時，先顯示本機資料，再背景更新已簽署的清單。使用者按「下載模型」才會取得所選的一份檔案。已安裝的模型可離線複盤。

## 選擇模型

| 牌桌 | 模型 ID | 計分設定 | FP32 | 混合 FP16 |
| --- | --- | --- | ---: | ---: |
| 三麻 | `3p` | A、B、C | 46.4 MB | 43.6 MB |
| 四麻 | `4p` | A、B、C | 47.1 MB | 44.3 MB |
| 四麻 H | `4p-H` | H | 47.1 MB | 44.3 MB |

上表是 2613 下載檔的十進位大小。安裝時還需要暫存與編譯空間。A、B、C 共用同一桌型的權重，H 有獨立權重。

**精度**預設自動。只有一份時使用已安裝的版本，兩份都有或尚未下載時優先選 FP32。可手動選 FP32 或混合 FP16，切換設定不會觸發下載。

**硬體**預設 `.all`。也能選 `.cpuOnly`、`.cpuAndGPU` 或 `.cpuAndNeuralEngine`。設定會保留到下次載入。Core ML 決定實際使用哪些運算單元。FP32 ML Program 不能使用 ANE，混合精度的效能則依裝置和模型而異。

## 在 App 接入

支援 macOS 14 以上、iOS 17 以上。Swift Package Manager 沒有外部執行期套件依賴。

```swift
.package(url: "https://github.com/Sunalamye/MiaiCoreML.git", from: "0.1.0")
```

| Product | 使用情境 |
| --- | --- |
| `MiaiCoreML` | 驗簽、模型管理、推論及每局獨立的歷史狀態 |
| `MiaiDownloads` | SwiftUI 設定頁，含繁中、英文、日文介面 |
| `MiaiReplay` | 離線讀取完整 MJAI JSONL，輸出每個決策點的建議、機率和動作 |
| `miai` | macOS 命令列工具 |

在 App 建立一份 `MiaiModelStore`，將同一份 store 交給設定頁和複盤流程。建立失敗或首次離線時，App 可保留既有功能，暫時停用 Miai 選項。

```swift
import MiaiCoreML
import MiaiDownloads
import SwiftUI

struct ModelSettings: View {
    let store: MiaiModelStore

    var body: some View {
        MiaiModelSettings(store: store)
    }
}
```

若已有自己的設定頁，先用 `store.downloads` 顯示本機可用的項目，再於背景執行 `try await store.refreshCatalog()`。更新失敗時保留原清單。將使用者選到的 `MiaiDownload` 交給安裝方法，按下取消時取消外層 Task。

```swift
import MiaiCoreML

func downloadTapped(_ selected: MiaiDownload, store: MiaiModelStore) async throws {
    try await store.install(selected) { progress in
        // 由主執行緒更新介面。回呼可能在背景執行緒上執行。
        print(progress)
    }
}
```

推論和雜湊檢查會佔用運算時間。請在背景執行複盤，並處理尚未安裝、檔案損壞及格式不合等錯誤。以下函式不會連線或下載。

```swift
import Foundation
import MiaiCoreML
import MiaiReplay

func reviewCompletedGame(_ data: Data, store: MiaiModelStore) throws -> MiaiReview {
    let model = try store.open(.fourPlayer)
    return try MiaiReplay.review(data, model: model, profile: .a, topK: 3)
}
```

新模型可以有不同的 ID。自訂介面請從 `store.downloads` 取得 `modelID`、`variant`、`precision` 和 `byteCount`，透過 `store.status(item)` 區分可下載、已安裝、更新或損壞。呼叫 `store.open(modelID:)` 載入指定系列。詳見[介面與狀態](docs/INTEGRATION.md)。

## 命令列

```sh
swift build -c release
MIAI="$(swift build -c release --show-bin-path)/miai"
"$MIAI" refresh
"$MIAI" list
"$MIAI" install 4p --precision fp32
"$MIAI" review 4p completed.mjai.jsonl A --hardware cpuOnly
"$MIAI" preferences --precision automatic --hardware all
"$MIAI" remove 4p --precision fp32
```

`refresh` 只更新清單。`list`、`review`、`preferences` 和 `remove` 只操作本機。預設存放在使用者的 Application Support 底下，可用 `MIAI_MODELS_DIR` 指定這個工具的專用資料夾。手動下載時，將 `catalog.json`、`v1.sig` 與所選的 `.aar` 放在同一目錄，再以 `miai refresh /path/to/files` 和 `miai install 4p /path/to/files --precision fp32` 匯入。

## 測量與適用範圍

M1 Max 的兩份回歸牌譜共產生 1,291 步推論。每組設定在 202 個多選決策點的首選都與 Mikiri 原生版一致。這些結果只涵蓋測過的牌譜和硬體。速度、峰值記憶體、動作機率和危險度的差異請見[完整數據](reports/benchmarks.md)。

- [模型清單、更新與簽署流程](docs/CATALOG.md)
- [轉換內容與署名](docs/CONVERSION.md)
- [重現轉換、測試與效能量測](docs/VALIDATION.md)

## 來源與授權

**[Miai Mahjong by nanomena](https://riichi.miai.moe/)**。原始模型來自 [Mikiri v2613](https://github.com/nanomena/mikiri/releases/tag/v2613)。模型經 Core ML 格式和精度轉換，沒有訓練或蒸餾。所有衍生權重沿用 [Miai Model License 1.0](licenses/MODEL-LICENSE.txt)，每份下載檔都含授權與修改說明。選用的牌譜投影程式改編自 [Mikiri，MIT 授權](licenses/Mikiri-MIT.txt)。

這是獨立的轉換與整合專案。請尊重原作者的公平遊戲要求，僅用於賽後複盤與研究，避免在與他人的對局中即時使用。
