# Personal Communication Agent — Codex-ready starter

版本：0.1.0-spec · 2026-12-09 · 產品規格與開發啟動包，非已完成 App。

跨聊天軟體的情境感知 AI 輔助鍵盤：理解對話、比較溝通策略、檢查草稿、從經授權的互動回饋改善個人化。iOS-first、local-first、stateless inference、可替換 Decision Model、可驗證的技能演化。

## 開始
在 macOS 解壓到新專案，開 Terminal：

```sh
cd communication-agent-starter
git init
./dev doctor
python3 -m venv .venv
source .venv/bin/activate
python -m pip install --require-hashes --only-binary=:all: -r engineering/dependency-lock/contracts.txt -r engineering/dependency-lock/gateway.txt
./dev test
./dev pstack prepare
```

prepare 只下載官方來源的社群 mirror 到隔離目錄，顯示完整 commit；不執行下載的腳本、不直接安裝。依 START_HERE 審查後 install；亦可先開 Codex，讓它協助審查。需要 Python 3.11+、Git、網路及 Codex；iOS 真機階段另需 Xcode、簽署與裝置。

開 Codex 專案根目錄，使用 START_HERE.md 的起始 prompt。完成 U00 再往下。安裝鎖定的契約套件後，`./dev test` 可離線執行。

- [開始與驗證](START_HERE.md)
- [PRD](docs/prd.md) · [架構](docs/architecture.md) · [研究來源](docs/research.md)
- [任務依賴](units/index.json) · [狀態](STATUS.md)
- [工程憲章](engineering/constitution.md) · [品質門檻](engineering/verification.md)

pstack 真正安裝來源是 backnotprop/pstack（Lauren Tan 上游 cursor/plugins/pstack 的跨 harness mirror）。本 ZIP 不冒充上游原始碼；安裝前需固定完整 SHA 並保存授權。產品授權尚待決策，不自行選定開源授權。
