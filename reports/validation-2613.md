# MiaiCoreML v0.1.1 與模型 2613 驗收紀錄

本次以三份 FP32 模型驗收。SDK 標籤鎖定在[受測提交 `8182b52`](https://github.com/Sunalamye/MiaiCoreML/commit/8182b523f29e10fc612d623b40e566b566c38140)。[模型 Release](https://github.com/Sunalamye/MiaiCoreML/releases/tag/models-2613) 與 SDK 各自定版。驗收報告和遠端清單在 `main` 分別提交，套件產品不夾帶清單或權重。

[重現步驟](../docs/VALIDATION.md) · [狀態與恢復](../docs/INTEGRATION.md) · [逐項異變紀錄](mutations-2613.jsonl) · [M1 Max 實測](benchmarks.md)

## 發布前的異變測試

SDK 822 項與 [Naki 整合提交 `a0b1995`](https://github.com/Sunalamye/Naki/commit/a0b19952f7c22c6af5eff1a6ca23b71fa2b15914) 140 項，合計 **962 份不同的修改，962 份都觸發指定測試失敗**。本輪沒有存活、等價排除、編譯失敗、當機、逾時或漏跑。這個數字只涵蓋下列矩陣。

| 群組 | 不同修改 | 主要檢查 |
| --- | ---: | --- |
| `projection` | 135 | 對照原生投影的手牌、座位、觀測欄位、向聽、合法動作與解碼 |
| `conversion` | 64 | 重新轉換計算圖，檢查注意力、遮罩、各輸出頭和 K/V |
| `artifact` | 72 | 來源、權重、轉換前置、簽署、打包、髒目錄、競態和中斷 |
| `http` | 72 | 下載與轉址、上限、斷線、檔案驗證、錯版清單與簽章、CLI 訊號和退出碼 |
| `swift` | 479 | 牌譜、歷史、硬體回落、偏好、管理頁、驗簽、版本、儲存、安裝與移除 |
| `naki` | 140 | 牌桌選擇、錄影、對局、雲端優先、複盤、取消、世代、動作對應與畫面狀態 |

每個測試執行者使用自己的副本。先驗證原碼，再一次改一處，編譯及執行指定測試，還原後再跑正常基準。以原檔路徑及整份修改後檔案的 SHA-256 去重。13 個執行者共 26 次前後基準全部通過。發布前的 Naki 測試使用相同提交的隔離套件參照，正式 GitHub 解析另行驗證。

`mutations-2613.jsonl` 的 SHA-256 為 `a797ffdff8449e17d1252329d6e3e507ce72f7584a2936daab3642f67e94c014`。首行列出受測提交、檔案摘要、範圍和數量，其餘各行保留前後基準或單項修改、測試、結束碼和日誌摘要。原始日誌含機器路徑，留在本機。`scripts/quality/results.py` 會重新建立計畫，比對每項修改、測試和日誌，並拒絕不完整結果。

開發期間的試跑曾漏掉七對子距離、首摸、安裝試算、歷史前進和偏好重讀。也發現測試本身對私有欄位反射或直接索引空的推薦可能當機。已改用能到達目標分支的資料、型別檢查與安全斷言。只在編譯階段就失敗、產生一樣的修改或未執行目標測試的草案均未列入。上表採修正後完整重跑的單次結果。另以 29 份有問題的結果測試驗收程式，包含非預期結束碼、缺測、舊日誌與錯誤的測試名稱，均被拒絕。

## 正常基準與狀態轉換

- SDK 的 Debug 與 Release 各通過相同 47 項 XCTest，核心 35 項、回放 9 項、管理頁 3 項，沒有略過。三個套件產品的 macOS 及 iOS 裝置目標共六次 Release 建置成功。
- 本機 HTTP 測試有 17 組檢查，共 56 次請求。涵蓋超量、斷線、短檔、內容被改、非預期轉址、簽章錯版、獨占安裝、訊號、離線重用與個別移除。SIGINT 和 SIGTERM 分別回傳 130、143。SIGKILL 後由下次操作清理可辨認的暫存工作。
- 發布前的 Naki 基準為 1,354 項 XCTest，含 13 項整合測試。六套 JavaScript 共 391 項。管理頁使用五種語言、兩種寬度量測，未模擬所有實機觸控操作。
- 首次離線時不建立模型目錄。驗簽後檢查 schema、revision、最低 SDK、系列 ID 和模型契約。拒絕降版、同 revision 更換內容及不相容的清單。以合成的 2614 中繼資料和拋棄式金鑰測試新系列、原系列更新、失敗回滾、取消及下架。2614 僅用於驗證流程。
- `status` 和 `open` 都檢查本機內容並執行試算。損壞、符號連結、舊版、資料夾放入額外檔案、根目錄被更換、下載期間清單更動及取消都有對應檢查。移除或修復時保留外來檔案。取消不會觸發硬體回落或覆蓋偏好。
- 舊三麻牌譜 9 局中有 5 局，舊四麻牌譜 2 局中有 2 局，缺少對手莊家首摸。補入未知牌後重新比對牌山與歷史步數。缺少座位時需要明確指定，和牌後不能追加寶牌，同一贏家重送不重複計算，多家榮和保留各自的事件。
- 以完整手順比對逐筆分析與複盤。每個工作階段獨立保存六層 K/V，包含跨越 127 步緩衝區、試算、失敗不提交、清空和下一局。硬體失敗路徑使用可控制的載入與推論錯誤測試，實際執行裝置另用 Instruments 記錄。

## 狀態轉換與失敗時的處理

表中列的是可觀察的狀態與相互影響的欄位。同一列可以包含多個非同步工作。右欄是逐項紀錄中的範例 ID，用它可以查到原檔、變更內容、執行的測試與結果。

| 管理狀態的元件 | 觸發與驗收條件 | 異變範例 |
| --- | --- | --- |
| 轉換工具 | 確認來源雜湊及輸入結構才建立計算圖。重新匯出時核對位置、遮罩和時間注意力 | `weights-digest`、`convert-temporal-index` |
| 打包與簽章 | 工作目錄不乾淨或發布時目標改變就中止。中斷不能留下半套目錄。拒絕異常金鑰路徑 | `staging-dirty`、`staging-restore`、`signing-symlink` |
| 清單載入 | 首次開啟、有效快取和損壞快取分開處理。簽章、最低版本或契約不符時保留可用資料 | `catalog-signature`、`catalog-min-sdk`、`catalog-contract` |
| 清單更新 | 兩個網址取得不同批次時成對重抓。拒絕回退和同版不同內容，以有效收據恢復快取下限 | `transport-pair`、`storage-revision`、`storage-cache-history` |
| 管理頁 | 先顯示本機項目。背景狀態讀取、更新、切換、安裝和取消交錯時，舊工作不得蓋掉新選擇 | `settings-cached`、`settings-busy`、`settings-cancel`、`settings-finish` |
| 下載 | 選定單一 FP32 檔案後才傳輸。限制來源與長度，保留超量原因。確認摘要後才解包 | `choice-precision`、`transport-redirect`、`delegate-reason`、`content-digest` |
| 安裝 | 每個模型獨占寫入，完成編譯和試算後重查清單才切換。中途換版或失敗保留舊版 | `storage-recheck`、`storage-validation`、`storage-rollback` |
| 磁碟狀態 | 已安裝要能實際載入。收據錯誤、實體檔案被換、模型輸出異常及根目錄改為連結都要被攔下 | `storage-status-smoke`、`storage-verify-before-open`、`storage-directory-link` |
| 移除與復原 | 升版和下架後仍可處理本機版本。從損壞狀態修復或移除時保護外來檔案及其他模型 | `storage-unlisted`、`storage-remove-save`、`storage-cleanup-foreign` |
| 命令列 | 收到終止訊號後中止作業、清理並回傳失敗。強制終止留下的受管工作在下次操作時復原 | `cli-stop-task`、`cli-exit`、`storage-cleanup-ownership` |
| 硬體偏好 | 初始自動。CPU、CPU 與 GPU 可共用同一份安裝，重啟保留選擇。損壞設定可保留副本 | `choice-default`、`choice-save`、`choice-preserve`、`storage-open-device` |
| 推論回落 | 載入或推論失敗時才依條件改用 CPU。同局重載不能換權重，取消不重試也不提交歷史 | `hardware-cancelled`、`hardware-before-commit`、`hardware-repeat`、`storage-reload-version` |
| 歷史狀態 | 試算不寫入。實際推論在輸出檢查通過後才推進。跨越環形邊界，重置後不帶入上一局 | `memory-probe`、`memory-advance`、`memory-slot`、`memory-reset` |
| 牌局投影 | 逐步維護牌山、向聽、拔北、槓、立直、和牌與合法動作。缺對手莊家首摸時補未知牌 | `table-wall`、`distance-pairs`、`table-kita`、`table-winner` |
| 牌譜分析 | 確認觀看座位、牌桌與計分規則，保留來源行號。拒絕錯序和終局後追加寶牌 | `replay-viewer`、`replay-default-h`、`replay-trace`、`table-dora` |
| Naki 選擇 | 三麻、四麻和局制分別保存。選用經驗證的 ID。退回內建引擎時不重設其他桌 | `preferences-sanma`、`preferences-yonma`、`preferences-reset`、`preferences-east` |
| Naki 對局 | 每局鎖定選擇，按順序處理事件。換局、重設、取消或重連時使舊請求失效。缺少完整手順就等下一局 | `inference-round-identity`、`inference-generation`、`inference-snapshot`、`inference-post-cancel` |
| 建議與操作 | 區分雲端、本機和內建來源，保留操作授權邊界，處理立直、赤五、拔北及動作去重 | `mapping-riichi`、`mapping-red`、`mapping-north`、`display-cloud` |
| 錄影 | 事件無法序列化時捨棄不完整輸出。讀取時檢查實體檔案、連結及上限，拒絕損壞行 | `recording-partial`、`review-link`、`review-cap` |
| Naki 複盤 | 每次建立獨立本機工作，保留分析來源。重新選檔或取消後不接受先前工作回傳的結果 | `review-viewer`、`review-model`、`review-stop`、`review-finish` |

清單的本機版本下限依賴仍然存在的有效快取或收據。使用者移除全部本機資料後，裝置無法記得先前的最高 revision。這個限制和金鑰輪替方式見[清單指南](../docs/CATALOG.md)。

## 模型與量測

原生參考為 [Mikiri v2613](https://github.com/nanomena/mikiri/commit/5437f90729039208f87f6202024e7c02d82fdf59) 的 Accelerate 後端。從核對過的上游權重重建，三份封裝與簽署前的清單位元組一致。另用 OpenSSL 驗證清單的 Ed25519 簽章。原文通過，改動一個換行、revision 或簽章均被拒絕。實際使用 v0.1.0 與 v0.1.1 交替讀取同一清單，舊版拒絕且保留有效快取。清單 schema 為 1，revision 為 2，最低 SDK 為 0.1.1。

| 模型 | 位元組 | SHA-256 |
| --- | ---: | --- |
| 3p | 46,425,450 | `13d1ced1efe715b8d74595ef09bfa4b2bff2a97258e3917bdb00b9c4a7b67dbb` |
| 4p | 47,057,774 | `44a41b1664a002a14e6195a65a5f2a5b63f44c50bbd740f62c12e202879526ed` |
| 4p-H | 47,057,744 | `a9affe7891bbfb179b5fd1ee06eca021c304e823497f5496a15a18c8f2ba266e` |

三麻 852 步、四麻 224 步、四麻 H 224 步，共 1,300 步和 220 個決策點。扣掉只有一個合法動作的情況，三種運算設定各自的首選都與原生參考相符，三麻 154/154、四麻 24/24、四麻 H 24/24。另以 CPU 核對複盤的來源行，並逐一比對每步最多三個推薦編號所對應的動作內容。各頭誤差、平均及 P95 延遲、程序記憶體和硬體事件見[量測報告](benchmarks.md)。

以上結果限本次兩份回歸牌譜和一台 M1 Max。四麻兩個模型共用同一份牌譜。未量測其他晶片、iPhone 或 iPad 實機效能，未使用真人線上對局驗證，亦不以這些結果推論實戰勝率。
