# ReplyKit

ReplyKit 是以 iOS 為起點的個人溝通助理。你可以匯入對話、比較不同解讀和回覆策略，再自行選擇要複製的文字。

[網站互動預覽](https://replykit-three.vercel.app/) · [本機預覽與 Vercel 設定](website/README.md)

## 目前可用

- **iOS 工作台與鍵盤**支援離線輸入、對話暫存和明確複製。截圖可選擇辨識範圍，並在裝置上用 Apple Vision 辨識。
- **本機記憶**依對話授權，保存加密的偏好、溝通目標及依據。偏好與目標都可搜尋、編輯、刪除和分開匯出。
- **開發用模型路徑**包含 Debug 回覆示範，以及 OpenRouter、TypeSafe 和 AnyJev 的合成契約測試。實際模型驗證範圍和發布門檻見 [專案狀態](STATUS.md)。

目前的 iOS 開發版可在模擬器使用。MVP 發布、進階 Agent 工作區、Android 和桌面版的進度見 [任務清單](units/index.json)。

## iOS Demo

1. 在聊天 App 截圖，從 iOS 截圖編輯器選 **分享 → ReplyKit 截圖助理**。核對、編輯辨識文字後，點 **使用這段對話**。
2. 在面板比較回覆、理解訊息或檢查草稿。支援 Apple 裝置端模型的 iPhone 也可使用 **追問**。選好文字後點 **複製並返回**，關閉截圖編輯器，再於原聊天室手動貼上。
3. 單句也可以用 ReplyKit 鍵盤。在原 App 複製訊息，點鍵盤上的貼上圖示，再選 **回覆** 或 **Agent**。長對話的多張截圖可從主 App 的 **對話整理** 匯入。

開發團隊配置代管試用工作階段後，在截圖助理核對或修改文字並點 **確認並使用這段對話**。GPT‑5.4 mini 會提出不同回覆策略和取捨、列出解讀依據，並準備草稿。你可以在 **追問** 輸入自己的問題。金鑰由 Gateway 保管。使用自備金鑰時，可在開發版點 **設定 OpenRouter**。送出前介面會說明分享範圍，截圖留在手機上辨識。

[iOS 執行與鍵盤安裝](apps/ios/README.md) · [本機辨識與合併驗證](evidence/U14.md) · [模型路徑驗證](evidence/I03.md)

## 本機開發

需要 Git 和 Python 3.11 以上版本。iOS 建置另需 macOS、Xcode 及 iOS Simulator。若手上已有工作樹，從 `./dev doctor` 開始。

```sh
git clone https://github.com/AiBuilderProgram4Team/replykit.git
cd replykit
./dev doctor
python3 -m venv .venv
source .venv/bin/activate
python -m pip install --require-hashes --only-binary=:all: \
  -r engineering/dependency-lock/contracts.txt \
  -r engineering/dependency-lock/gateway.txt
./dev verify offline
```

已安裝的 pstack 隨 Git 工作樹取得。離線驗證會核對其鎖定版本與完整性。更新 pstack 時依 [開發入口](START_HERE.md) 審查並固定來源版本。

`./dev verify gateway` 使用合成資料驗證 Gateway 的帳戶驗證、路由與限額。Local-only、Self-hosted 與 Managed 的分工見 [架構](docs/architecture.md#data--deployment)。

`./dev verify self-host` 用 Docker Compose 驗證 Linux 自架版的合成請求、啟動與重建。需要 Docker 引擎。 [自架測試說明](deploy/fixture/README.md)

`./dev verify external-agents` 驗證本機 API、MCP stdio、外部 Agent 權限、Python／TypeScript 客戶端與合成評估。TypeScript 測試使用 Node 26。 [U44–U49 檢查點](STATUS.md#full-product-execution)

## 執行與驗證 iOS

在 Xcode 開啟 [iOS 專案](apps/ios/CommunicationSpike.xcodeproj)，選 `CommunicationSpike` scheme 和 iPhone 模擬器後執行。完整自動驗證預設使用 iPhone 17 與 iOS 26.5。

| 指令 | 檢查範圍 |
| --- | --- |
| `./dev verify ios` | Swift 測試 |
| `./dev verify ios-simulator` | Swift 測試、模擬器 UI 測試、未簽署的 Release 套件檢查 |

鍵盤啟用、截圖和本機記憶操作見 [iOS 指南](apps/ios/README.md)。

## 專案文件

- [開發入口](START_HERE.md) · [目前狀態](STATUS.md) · [驗收規則](engineering/verification.md)
- [產品規格](docs/prd.md) · [架構](docs/architecture.md) · [評估](evaluations/README.md)

產品發布與授權方式待確認。pstack 的來源版本與授權記錄在 [依賴鎖定](engineering/dependency-lock/README.md)。
