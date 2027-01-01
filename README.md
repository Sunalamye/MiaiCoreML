# MiaiCoreML

在 Apple 裝置上用 Swift 分析立直麻將。三麻、四麻和四麻 H 共用一套本機推論介面，支援逐筆對局事件與整份牌譜複盤。

[Swift 套件 v0.2.1](https://github.com/Sunalamye/MiaiCoreML/releases/tag/v0.2.1) · [模型 2613](https://github.com/Sunalamye/MiaiCoreML/releases/tag/models-2613) · [介面與狀態](docs/INTEGRATION.md) · [M1 Max 實測](reports/benchmarks-0.2.0.md) · [0.2.1 驗收](reports/validation-0.2.1.md) · [0.2.0 驗收](reports/validation-0.2.0.md) · [2613 初版驗收](reports/validation-2613.md) · [重現步驟](docs/VALIDATION.md)

## 按需下載

安裝套件或啟動 App 都不會下載權重。開啟管理頁時，先顯示本機資料，再向 GitHub 檢查已簽署的模型清單。**點「下載模型」才會取得選中的那一份。** 驗證檔案、編譯和試算成功後才可選用。已安裝的模型可離線使用。

| 牌桌 | 模型 ID | 支援的計分設定 | 2613 下載大小 |
| --- | --- | --- | ---: |
| 三麻 | `3p` | A、B、C | 46.4 MB |
| 四麻 | `4p` | A、B、C | 47.1 MB |
| 四麻 H | `4p-H` | H | 47.1 MB |

每款模型只有一份 FP32 權重。上表採十進位，裝置還需暫存和編譯空間。硬體預設自動，可選 CPU 或 CPU 與 GPU。設定保存在本機，下一次載入時生效。切換硬體不需要重新下載。

[Naki](https://github.com/Sunalamye/Naki) 的整合入口在「設定 → AI → 本機模型」。可分別選擇四麻與三麻模型，也可保留內建的 Mortal 和 AkagiSanma。

運算設定損壞時，管理頁可保留原檔並恢復自動選擇。已安裝的模型仍在原處，不需重新下載。

## Swift Package Manager

支援 macOS 14、iOS 17 以上。使用 Swift 5.9 以上，無外部執行期套件相依。

```swift
.package(url: "https://github.com/Sunalamye/MiaiCoreML.git", exact: "0.2.1")
```

| 產品 | 用途 |
| --- | --- |
| `MiaiCoreML` | 清單驗簽、安裝、硬體選擇、Core ML 推論與每局歷史 |
| `MiaiDownloads` | SwiftUI 模型管理頁，支援繁中、簡中、英文、日文、韓文 |
| `MiaiReplay` | MJAI 事件、觀測編碼、合法動作、逐步分析和完整複盤 |
| `miai` | macOS 命令列工具 |

用同一個 `MiaiLibrary` 連接管理頁和外層選單。管理頁負責安裝及移除，宿主在外層列出 `library.installed(players: 3)` 與 `library.installed(players: 4)`。使用者選取模型後，先呼叫 `try await library.verifySelection(item)`，再依其 `variant.players` 儲存回傳的 `modelID`。保留原本的選擇直到新模型通過試算。

```swift
import MiaiCoreML
import MiaiDownloads
import SwiftUI

@MainActor
struct ModelSettings: View {
    @ObservedObject var library: MiaiLibrary
    let loaded: MiaiModelInfo?
    @AppStorage("analysis.3p") private var three = ""
    @AppStorage("analysis.4p") private var four = ""

    var body: some View {
        MiaiModelSettings(library: library, preferred: Set([three, four].filter { !$0.isEmpty }),
                          loaded: loaded) { id in
            if three == id { three = "" }
            if four == id { four = "" }
        }
    }
}
```

模型的 `info.title` 包含簽署名稱與版本。管理頁可同時呈現本機版本、可用更新及當前載入版本。對局側欄與複盤結果應記下當時的 `model.descriptor.info`，讓背景更新不會改變較早的分析來源。從 0.1.1 升級時，請將舊的 `onUse` 選用流程移到外層選單。

在背景載入模型。事件請依序送入同一個分析器，每次傳入一行 MJAI JSON，從 `start_game` 開始。完整牌譜也可直接交給 `review`。

```swift
import Foundation
import MiaiCoreML
import MiaiReplay

func review(_ data: Data, modelID: String, store: MiaiModelStore) throws -> MiaiReview {
    let model = try store.open(modelID: modelID)
    return try MiaiReplay.review(data, model: model)
}

func analyze(_ events: [Data], seat: Int, model: MiaiModel) throws {
    let stream = try MiaiAnalyzer(model: model, seat: seat)
    for json in events {
        if let decision = try stream.consume(json)?.decision {
            print(decision.line, decision.options)
        }
    }
}
```

自訂介面請從 `store.downloads` 讀取模型 ID，讓相容的新模型可直接透過[簽署清單](docs/CATALOG.md)提供。推論、複盤和檢查本機狀態都不會發出網路請求。

## 命令列

```sh
swift build -c release
MIAI="$(swift build -c release --show-bin-path)/miai"
"$MIAI" refresh
"$MIAI" list
"$MIAI" install 4p
"$MIAI" review 4p completed.mjai.jsonl A --hardware cpuOnly
"$MIAI" preferences --hardware all
```

- `refresh` 只更新清單。`install` 在尚無清單時會先取得清單。`list`、`review`、`preferences`、`remove` 只操作本機。
- 舊牌譜缺少 `start_game.id` 時，加入 `--viewer 0` 等明確座位。從 0 起算，不能覆寫原有座位。新版錄影會讀取開局記錄的賽制。舊牌譜缺少賽制時，東風局加入 `--east-only`，省略時命令列沿用半莊。明確指定的值不得與錄影衝突。
- 手動匯入時將 `catalog.json`、`v1.sig` 和一個 `.aar` 放在同一目錄，執行 `miai refresh /path/to/files` 和 `miai install 4p /path/to/files`。匯入與線上下載共用驗簽和完整性檢查。
- 預設儲存在 Application Support 的 `MiaiCoreML` 目錄。命令列可用 `MIAI_MODELS_DIR` 指定專用目錄。需要移除四麻模型時執行 `miai remove 4p`。

## 驗證範圍

兩份回歸牌譜經三款模型共產生 1,300 步推論、220 個決策，其中 202 次有多個合法動作。M1 Max 上三種硬體設定的首選均與原生 Mikiri 一致。這組樣本只驗證轉換結果，不能推論其他裝置效能或模型勝率。

- [延遲、記憶體、實際運算單元、機率及危險度誤差](reports/benchmarks-0.2.0.md)
- [清單與安裝規則](docs/CATALOG.md) · [狀態與故障處理](docs/INTEGRATION.md)
- [重現轉換、對拍及異變測試](docs/VALIDATION.md) · [轉換說明](docs/CONVERSION.md)

## 來源與授權

**[Miai Mahjong by nanomena](https://riichi.miai.moe/)**。原始權重來自 [Mikiri v2613](https://github.com/nanomena/mikiri/releases/tag/v2613)。社群將原始張量與運算圖轉為 Core ML，沒有重新訓練或蒸餾。權重適用 [Miai Model License 1.0](licenses/MODEL-LICENSE.txt)，每份下載檔都含授權和修改聲明。牌譜投影程式改編自 [Mikiri，MIT 授權](licenses/Mikiri-MIT.txt)。

作者在[發布說明](https://github.com/nanomena/mikiri/releases/tag/v2613)中建議避免於線上真人對局使用即時輔助。這是公平遊戲建議。使用者應自行確認並遵守所使用服務的規範。
