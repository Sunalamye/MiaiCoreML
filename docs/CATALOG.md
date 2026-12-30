# 發布模型與維護清單

Swift 套件依語意化版本發行，首個可用的模型清單需要 `v0.1.1`。模型另用 `models-2613` 之類的 Release。已安裝的 App 可以透過相容清單取得新模型，無須跟著模型重新發行套件。

## 信任來源

- [catalog/v1.json](https://raw.githubusercontent.com/Sunalamye/MiaiCoreML/main/catalog/v1.json) 為可更新的資料，搭配 [catalog/v1.sig](https://raw.githubusercontent.com/Sunalamye/MiaiCoreML/main/catalog/v1.sig)。
- 簽章使用 Ed25519，透過 CryptoKit 驗證 JSON 的原始位元組，含最後換行。`v1.sig` 是 64 位元組簽章的單行 Base64 文字。驗簽公鑰隨 SDK 發行。App 不向網路索取公鑰。
- SDK 沒有模型清單或模型權重資源。管理頁讀取上次可用的本機資料，再並行取得 JSON 與簽章。GitHub 快取尚未同步時，兩份檔案可能暫時不相符。驗簽失敗時會給兩個請求附上同一個隨機參數，重新取回一組。重試仍失敗則沿用本機資料。
- 可從本機目錄匯入已簽署的快照，仍須通過相同驗簽和版本檢查。首次沒有網路、快取或安裝收據時，清單為空。

## 格式 v1

| 欄位 | 用途 |
| --- | --- |
| `schema` | 必須為 1 |
| `revision` | 正整數，每次修改清單內容都要遞增。同一版只接受相同 JSON 位元組 |
| `minSDK` | 三段數字版本。本次為 `0.1.1`。較舊的 SDK 會拒絕整份清單 |
| `models` | 1 至 256 個下載項目，每個系列 ID 只允許一個項目，忽略大小寫後仍須唯一 |
| `modelID` | 1–48 個 ASCII 字元，以英數開頭，後面可含底線與連字號。更新須維持原大小寫與牌桌契約 |
| `displayName` | 自 revision 3 起必填，1–96 個字元，禁止控制字元和首尾空白 |
| `source` | `name` 為署名，`url` 是核可主機的 HTTPS 來源連結，僅供顯示 |
| `players` | 3 或 4，必須與 `variant` 相符 |
| `variant` | 現有輸入形狀、投影及計分契約，支援 `3p`、`4p`、`4p-H` |
| `contract` | v1 為 1，模型的輸入輸出名稱、形狀與型別也要相符 |
| `version` | 1–12 位正整數字串，禁止前導零。用於 Release 標籤，須與模型中繼資料一致，同系列不接受降版 |
| `precision` | 只接受 `fp32`。這個欄位用來驗證檔案格式 |
| `filename` | `Miai-<modelID>-<version>-<precision>-<SHA256 前 12 碼>.aar` |
| `byteCount`、`sha256` | 1–1,073,741,824 位元組及完整 64 碼小寫十六進位 SHA-256 |
| `checkpointSHA256` | 上游權重的 SHA-256，須與編譯後模型聲明的值相同 |

revision 3 沿用契約 1 與原有三份 FP32 檔案，保留 `minSDK: 0.1.1`。0.1.1 可略過額外欄位，0.2.0 從簽章還原顯示資訊，也能讀取前兩版快取及已驗證收據。新版顯示資訊可獨立更新，歷史 Release 的清單快照保持原樣。既有安裝只在同一資產且有有效簽章時採用新名稱。

清單不接受自訂下載主機。套件從 ID、版本和檔名組合出固定網址。

```text
https://github.com/Sunalamye/MiaiCoreML/releases/download/models-<version>/<filename>
```

只接受 GitHub 發布路徑以及 GitHub 資產主機的 HTTPS 轉址。正式版不支援任意 HTTP 鏡像。清單本身拒絕轉址，權重只允許轉往 `release-assets.githubusercontent.com` 或 `objects.githubusercontent.com`，並限制 HTTPS 和標準連接埠。先核對大小與完整雜湊，再解開 Apple Archive、編譯、核對模型描述、試跑及產生安裝收據。收據保存驗證過的清單與編譯檔雜湊。

## 發布相容的新模型

1. 先逐項確認上游權重、授權與介面。依[驗收指南](VALIDATION.md)產生 Core ML 套件。現有轉換工具固定在 2613，新的上游版本需另外審查張量與投影，不能只更改檔名。若新模型沿用現有形狀、編碼、計分及來源授權契約，修改離線轉換流程即可，無須替換用戶端。
2. 在新的 `models-<version>` 草稿 Release 準備模型資產。每份檔案都包含 `Model.mlpackage`、`MODEL-LICENSE.txt` 和 `NOTICE.txt`。發布者維護的檔案還包括 `CONVERSION.md`。不要覆寫已公開的同名資產。
3. 從目前完整清單製作下一版，保留其他仍支援的系列。沿用 ID 表示更新，新增 ID 表示可並存的新模型。提高 revision。新版本如仍能使用現有契約，維持相容的 minSDK。若引入未知契約或格式，先安排新版 SDK 和新的相容性策略，切勿使舊客戶端的首次安裝失效。
4. 以維護者金鑰簽署最終 JSON。`scripts/pack.py --sign` 可直接產出完整的 2613 發布快照。其他版本可用 `swift scripts/sign.swift sign /path/to/catalog.json /path/to/v1.sig`。簽署後不要重新格式化 JSON。
5. 用乾淨的 `MIAI_MODELS_DIR` 執行 `miai refresh /path/to/release`，逐項執行本機安裝及複盤。驗證成功後，為所有模型、授權、說明、清單及簽章建立 `SHA256SUMS`，再上傳草稿。跑完正常測試、完整異變矩陣並審查對應的 commit 與報告。任何未執行、存活、崩潰、編譯失敗或逾時都必須另外處理，禁止計成測試偵測成功。核對 GitHub 資產名稱、大小、雜湊後先發布模型。
6. 將同一組 `catalog.json` 和 `v1.sig` 以 `catalog/v1.json`、`catalog/v1.sig` 兩個檔案放在 main 同一筆 commit。只更新這兩個檔案即可讓相容用戶端發現模型。不要把權重、私鑰或暫存收據加入 Git。此目錄位於 SwiftPM 所有 target 之外，不會成為 App 或套件的執行期資源。
7. 在沒有 GitHub 登入的程序執行 `miai refresh`，確認清單、單一下載、轉址、校驗和離線開啟。若要撤回遠端項目，請用更高 revision 發布修正清單。較低 revision 會被拒絕。

## 金鑰與復原

僅在建立全新信任根時使用 `swift scripts/sign.swift generate`。此工具會在維護者家目錄的專用目錄建立權限 0600 的私鑰，拒絕覆寫既有金鑰，僅輸出公鑰。既有專案請用 `swift scripts/sign.swift public-key` 確認與 SDK 一致。請在受控的離線位置保留金鑰備份。替換信任根需要已部署的用戶端支援。

快取使用單一檔案原子換入，驗證與 revision 檢查失敗時不覆蓋舊資料。可驗證的安裝收據也用於恢復清單與 revision 下限。清除整個 App 資料或刪除所有快取和收據後，裝置不再擁有原先記錄的最高 revision。若只刪快取，裝置能恢復的下限是現存有效收據中最高的 revision。這項保護不涵蓋可任意覆寫整份本機資料的攻擊者。

每個系列以目錄鎖協調安裝與刪除。發生中斷時，原子交換會留下完整的舊版或新版。強制終止無法執行一般清理，下一次對同一項安裝或移除時，才會清掉符合格式的暫存作業。運行中的複盤使用已開啟的模型，新開啟的工作階段會使用新的版本。
