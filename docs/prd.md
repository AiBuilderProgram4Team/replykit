# PRD — Personal Communication Agent

## 目標與價值
面向日常聊天者、學生、職場及重視溝通品質的使用者。不是替使用者操控關係，而是降低思考負擔、讓意圖與表達一致、理解不同策略，保留本人決策。差異化假設：語意化脈絡取得 + Intent/Strategy/Style 分離 + 特定關係的事後觀察 + 可測試、可回滾的 skills。競品 ReplySense/SLIDD/Subtext 已各自具備畫面理解、回覆生成、風險分析；Beeper 整合私人通訊但依賴平台限制。以實測而非行銷主張驗證差異。

## User stories 與核心需求
| ID | 使用者故事及驗收摘要 | 階段 |
|---|---|---|
| FR-CTX-001 | 我能主動取得授權畫面或手動分享/貼上，看到捕捉狀態、停止；無權限時不捕捉 | P1 |
| FR-CTX-002 | 我能確認辨識的氣泡、發送者、順序；低信心可修正或標 unknown | P1 |
| FR-CTX-003 | 我能滑動收集多畫面，重複訊息不被誤刪；不確定拼接則保留分段 | P2 |
| FR-KBD-001 | AI 鍵盤可基本離線輸入、切換回原鍵盤；Full Access 關閉仍可使用基本功能 | P1 |
| FR-KBD-002 | Reply/Understand/Review 一至數次操作，不必離開聊天 | P1 |
| FR-KBD-004 | 建議回填前驗證當前 context、draft、recipient、expiry；無法驗證時僅明確複製，不自動傳送 | P1 |
| FR-AGT-001 | 回覆建議具有不同策略，每則附簡短取捨；可保留原稿或不回覆 | P1 |
| FR-AGT-002 | 解析區分明確事實、推測、未知；不聲稱知道對方心理 | P1 |
| FR-AGT-003 | Firewall 依意圖檢查草稿、提出替代文字；不強迫改寫，不以客觀總分評判人 | P1 |
| FR-MEM-001 | 選用本機記憶；使用者可查看、更正、刪除及停用 | P2 |
| FR-REL-001 | 下次授權取得同一聊天室時，對應已觀察到的實際發送及後續反應，依原意圖評估；缺證據不更新 | P2 |
| FR-SKL-001 | 技能以版本執行；個人偏好與核心 skill 分離；候選 patch 通過凍結測試及審核才啟用 | P2 |
| FR-MDL-001 | 可替換生成/決策模型；以明確契約、成本、延遲、授權及品質比較 | P1/P2 |
| FR-APP-001 | 管理 Agent、People、Skills、Settings；展示學習來源、刪除及回滾 | P2/P3 |
| FR-SKL-002 | 社群 declarative skill 匯入、fork、版本/權限檢查；不分享私人資料 | P3 |

## UX
首次啟動：用途與隱私 → 基本鍵盤設定 → 選用 Full Access/擷取 → 合成對話教學。預設 Assistive：按需分析，不默認記憶。鍵盤 Quick actions：回覆、解析、評估；進階 Agent 自訂意圖/技能；回覆候選顯示策略標籤及一句解釋、點擊回填（需驗證）。長按詳情可展開多維評估。無權限、離線、過期、模型錯誤均提供清楚的安全降級。Main App 四頁：Agent（偏好與候選學習）、People（事實/觀察/假設/證據）、Skills（版本、權限、回滾）、Settings（capture、provider、retention、consent、export/delete）。不做關係健康分數或回覆率排行榜。

Context 模式：Snapshot=單次；Session=短期授權滑動；Memory=獨立的保存/檢索 opt-in；Live=未來，需重新驗證 OS 與審核。Assistance 模式：Quick Reply、Understand、Firewall、Coach、Custom。Agent profile：Authentic/Balanced/Growth 及情境技能組合（預設 Balanced）。權限不隨 profile 自動擴張。

## 範圍
P0 spike/開發環境；P1 合成資料 + 真機最小流程；P2 差異化 MVP：Session、偏好、關係事後學習、受控技能更新與模型比較；P3 公開 beta 需合規/安全審核，第三方技能、profiles、BYOK/self-host；P4 Android/desktop、Live、marketplace、on-device decision。無自動發送、無非官方聊天協議、無持續隱性監聽、無心理診斷、無付費系統在 MVP。

## 成效衡量
任務完成時間、修改距離（只限觀察得到且授權）、使用者主觀意圖符合度、解釋有用程度、盲測偏好、保留/刪除理解、模型成本及延遲。對方回覆速度/長度/回覆率不是 reward；實際反應是有偏的觀察，不是因果效果。基準比較：一般 LLM 手動貼上、LLM+skills、決策模型、adaptive。採集真人資料前明確授權與合法依據；優先合成資料。

## 商業假設
Community 自架、Free 限量、Pro 個人化/代管、Creator 後續；待訪談、留存與成本驗證。一般使用者不需自架。開源範圍與授權、定價、最小 OS、法律審查尚待決策。
