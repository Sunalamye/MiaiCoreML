# App 整合與狀態

## 模型管理頁

建議將 `MiaiModelStore` 作為 App 共用的服務。`try MiaiModelStore()` 不建立目錄或發出請求。macOS 和 iOS 都使用 Application Support 下的 `MiaiCoreML` 專用目錄。若指定其他位置，請使用 App 自己管理的本機目錄，不要與其他模型管理程式共用。使用網路的沙盒 App 需允許對外連線。

1. 首次開啟先讀 `store.downloads` 和 `store.status(item)`。空清單不會妨礙其他功能。
2. 開啟模型管理頁才背景呼叫 `try await store.refreshCatalog()`。這會嘗試抓取兩份小型中繼資料。遇到失敗請顯示上次可用資料並提供重試。
3. 以 `modelID` 區分系列，以 `variant` 選擇投影契約，以 `precision` 選擇檔案。自訂頁面不要硬編碼模型名稱。`.automatic` 是選擇規則，沒有同名的下載檔。
4. 使用者按下載或更新才呼叫 `try await store.install(item)`。安裝前、提交前都會確認所選項目仍在已簽署的清單裡。若收到 `.catalogChanged`，重新讀取清單讓使用者選擇。
5. 頁面消失或使用者按取消時，取消該安裝 Task。取消會在檔案操作或編譯的檢查點生效。完成原子切換之後視為已安裝。
6. 移除時使用 `try store.remove(item)`。另外一種精度、其他系列和偏好不受影響。

`MiaiModelSettings(store:)` 已處理以上流程。若只需要底層 API，可僅連結 `MiaiCoreML`。要處理牌譜再加入 `MiaiReplay`。三個產品都不含模型清單或權重，`MiaiDownloads` 的資源是介面翻譯。

| 狀態 | 判定與處理 |
| --- | --- |
| `notInstalled` | 可以下載一份，離線時不下載 |
| `installed` | 描述與本機收據相符，開啟時再核對已編譯檔案雜湊 |
| `updateAvailable` | 目錄仍可用。下載、驗證和試跑新版成功後才原子切換 |
| `damaged` | 缺少預期檔案或目錄異常。可嘗試重新安裝已簽署的項目 |

`status` 是快速的中繼資料檢查。若 `open` 發現位元損壞，請顯示修復操作並重新呼叫 `install`。對於不明檔案、連結或沒有管理標記的目錄，套件會拒絕直接取代。已安裝而後續清單不再列出的版本仍可從本機使用和移除。

## 偏好與失敗回退

```swift
try store.savePreferences(.init(precision: .mixed, hardware: .cpuAndGPU))
let selected = try store.resolve(modelID: chosenID)
let loaded = try store.open(modelID: chosenID)
```

- 偏好以 store 為單位保存。`open` 不連線，也不自動安裝第二份檔案。如果明確指定的精度不存在，會回報錯誤。
- 自動精度先沿用已裝的版本，兩種都有時優先 FP32。若載入或檔案核對失敗，可使用本機另一份相容版本。`loaded.descriptor` 會指出實際精度。
- 使用非純 CPU 配置載入或預測失敗時，若允許回退，套件以相同模型版本在 CPU 重試。重試不會再次提交前一步的歷史。可讀取 `requestedHardware`、`configuredHardware` 和 `fellBackToCPU`。這些欄位無法證明哪個運算單元執行了某一層。
- 以 `allowFallback: false` 測試特定設定時，套件停用重試。硬體選擇仍受 Core ML 約束。參考 [Apple 的 ML Program 精度說明](https://apple.github.io/coremltools/docs-guides/source/typed-execution.html)。

## 牌譜與推論

`MiaiReplay.review` 接受單一視角、有 `start_game` 到 `end_game` 邊界的 MJAI JSONL。每局須有起始手牌和分數、事件及 `end_kyoku`。會隱藏其他玩家的起手牌和摸牌，移除 Naki 的附加欄位，轉換三麻拔北事件。遇到快照、缺少自己手牌、格式無法辨識或不支援的事件就停止。這個解析器不重建未錄製的事件，也不作完整牌局合法性裁判。

複盤結果按原始行號、局和候選動作排列。`options` 只包含合法候選，`actionJSON` 保留 MJAI 結構，`reach_dahai` 表示立直及打牌的組合。需要危險度或完整機率時，傳入 `onFrame`，該回呼也包含強制動作步驟。回呼應立即處理需要的欄位，避免保留整場的所有張量。

自行投影時，每位觀察者建立獨立 `MiaiSession`。每局開始呼叫 `reset()`。`advance` 在完成預測和輸出檢查後更新環形歷史，`probe` 只讀取。每次使用下列展平的資料，維度從左到右排列。

| 欄位 | 三麻 | 四麻及 H |
| --- | --- | --- |
| `cells`，Int32，空位為 -1 | 31 × 60 | 39 × 72 |
| `legal`，UInt8，至少一個 1，其他為 0 或 1 | 409 | 684 |
| `policy` 與 `logits` | 409 | 684 |
| `endings` | 409 × 32 | 684 × 32 |
| `danger`，實體牌 × 對手 × 類別 | 29 × 2 × 7 | 37 × 3 × 7 |
| `values` 與 `temperature` | 64 與 1 | 64 與 1 |

不同牌局間不要共用狀態。模型與工作階段各有鎖，App 仍應依時間順序提交牌局事件。錄製與複盤資料由呼叫端持有，不會傳送到下載伺服器。
