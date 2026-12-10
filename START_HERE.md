# Codex 開工入口

## 1. 啟動
`./dev doctor`、`./dev test`。先讀 [目前狀態](STATUS.md)、[PRD](docs/prd.md) 和 [架構](docs/architecture.md)。新環境先完成 U00。U00 驗收後可用 `./dev verify offline` 一起檢查 pstack 完整性和離線測試，再跑 `./dev next`。

`./dev status` 會列出進度和缺少的依賴，`./dev next --all` 會列出所有可開工單元。沒有新工作時，終端機會提示可接續的單元。兩個命令都支援 `--json`，其中 `next` 的 JSON 只列新工作。開始後在 `units/state.json` 記為 `IN_PROGRESS`，整合驗證交由獨立 reviewer 和 verifier。驗收後才記為 `DONE`。等待外部資源的工作記為 `BLOCKED` 並附原因。最後把可重現命令、結果與待辦寫進 Unit 的 evidence。

仍能在本機推進的單元維持 `IN_PROGRESS`，把缺少的外部驗收列入 `external_blockers`。外部驗收完成後更新驗證證據及狀態。

## 2. 真正使用 pstack（必須）
- `./dev pstack prepare`：clone mirror 到 `.bootstrap/pstack`，顯示 commit；此目錄不是 Codex skills 路徑。
- 審查 `.bootstrap/pstack/README.md`、LICENSE、`skills/poteto-mode/`、所有將安裝的 skill 與 scripts / references / agents/openai.yaml；核對上游及 mirror 差異。不可盲目執行下載指令。必要時使用隔離環境。以 `git -C .bootstrap/pstack rev-parse HEAD` 取得 40 字元 SHA。
- 人類確認該 SHA 後：`./dev pstack install <完整SHA>`。腳本複製原始 skills（包含其資源）至 `.agents/skills/`，保存授權與樹雜湊鎖。若已存在非相同技能，不覆蓋。鎖定後不得無審查更新。
- `./dev pstack verify`。重新啟動 Codex 以載入 skills，確認 `$poteto-mode` 可以觸發，依 mirror 指引執行 setup（先閱讀，不強迫使用其他模型）。檢查 tdd/no-comments/architect 等技能與現有 Codex 能力。若 skill 要求不存在的工具，記錄並以 Codex 原生能力或明確人工步驟取代；不可假裝完成。不得啟用外部通知、部署、自動 merge、未批准的 MCP。
- 將 U00 的真實操作紀錄寫入 `evidence/U00.md`，包括 SHA、Codex 版本、技能呼叫證據、測試結果及 reviewer。由人類批准後更新 `units/state.json`。不要把安裝成功當作所有 pstack workflow 已驗證。

初次解壓直接給 Codex 的 prompt（pstack 尚未安裝）：

```text
Read AGENTS.md and START_HERE.md. Execute U00 only. Use the real pstack mirror; prepare and review it, ask me to approve the exact SHA before installation. Run the local checks. Do not mark U00 complete without evidence. Do not start product implementation until U00 passes.
```

安裝完成並重啟 Codex 後：

```text
$poteto-mode
Read START_HERE.md and run ./dev next. Execute one ready Unit at a time using pstack and test-first development. Verify real behavior and record independent evidence. Continue with the next ready Unit when the acceptance rules in engineering/verification.md are met.
```

## 3. 每個 Unit
讀相關契約、BDD、ADR；提出最小方案；先寫會失敗的行為測試，再實作、重構、執行驗證；由獨立 reviewer 審查；提交 evidence 與更新狀態。若需改契約，先提出 ADR 與消費方相容性測試。iOS 開發先用 Simulator 跑合成資料流程，依 [驗證準則](engineering/verification.md) 集中執行必要的真機測試。分別記錄 Simulator 和真機結果，缺少必要真機證據時保留對應關卡的阻礙。

U13 是 MVP 里程碑。依賴已滿足的 U14–U49 可在 MVP 發版等待期間繼續開發。U43 管理原產品發版，Phase 9 外部 Agent 接入有獨立的權限、平台與評估關卡。

已驗證且可獨立交接的工作段落提交本機後，依專案擁有者授權推送到 `origin/master` 並核對遠端 commit。
