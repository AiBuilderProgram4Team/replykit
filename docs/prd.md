# PRD — Personal Communication Agent

## 目標與價值
面向日常聊天者、學生、職場及重視溝通品質的使用者。不是替使用者操控關係，而是降低思考負擔、讓意圖與表達一致、理解不同策略，保留本人決策。差異化假設：語意化脈絡取得 + Intent/Strategy/Style 分離 + 特定關係的事後觀察 + 可測試、可回滾的 skills。競品 ReplySense/SLIDD/Subtext 已各自具備畫面理解、回覆生成、風險分析；Beeper 整合私人通訊但依賴平台限制。以實測而非行銷主張驗證差異。

ReplyKit 的完整產品是以溝通意圖為核心的 Personal Communication Agent。iOS 與 Android 鍵盤、macOS 與 Windows 浮動助理、Main App 和未來第三方介面共用 Agent 行為與評估規格。使用者能比較回覆策略與取捨，在送出前檢查草稿，在確認實際發送及後續反應後回顧溝通目的。經授權的 Evidence 可改善聯絡人層級偏好、Profiles 和 Skills，並讓使用者查來源、修正、拒絕或回滾。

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
| FR-APP-002 | 在 iOS 工作台貼入對話、比較建議、選擇並複製，也能找到使用指南 | iOS 增量 |
| FR-SKL-002 | 社群 declarative skill 匯入、fork、版本/權限檢查；不分享私人資料 | P3 |

## UX
首次啟動：用途與隱私 → 基本鍵盤設定 → 選用 Full Access/擷取 → 合成對話教學。預設 Assistive：按需分析，記憶需明確開啟。鍵盤 Quick actions 包含回覆、解析及評估。進階 Agent 可自訂意圖和技能；回覆候選附策略與解釋，只有已驗證收件與草稿時才可確認回填，其他情況使用明確複製。長按詳情可展開多維評估。權限不足、離線、過期或模型錯誤時提供清楚的安全降級。關係觀察以情境、範圍和來源呈現。

Context 可透過 Manual Import、Snapshot、短期 Session 或平台允許的 Live 取得。Memory 和 Learning 各自獨立授權。Assistance 包含 Quick Reply、Understand、Firewall、Coach 與 Custom；使用者保留原稿、不回覆及暫時結束對話的選擇。Agent Profile 共用同一套 Runtime，組合 Authentic、Balanced、Growth 策略和情境技能；權限不隨 Profile 擴張。Main App 將個人化、People、Skills、Evolution 和 Privacy 放在各自任務的入口，讓候選學習、分享與撤銷可查閱。

iOS 截圖分享是獨立的 Snapshot 入口。使用者可在 iOS 截圖編輯器選範圍，再於分享面板核對、修改並確認 OCR 片段。回覆比較、理解脈絡和草稿檢查可在面板本機執行。支援裝置端模型時可繼續提問，並可明確選擇是否附上回覆草稿。所有追問限於本次核對的片段，離開面板、修改片段或逾期即失效。選定回覆後由使用者貼到原聊天室，安裝 ReplyKit 鍵盤為選配。

Live Capture Session 由使用者針對指定來源明確啟動，選擇 5、15 或 30 分鐘，並可隨時停止及清除。擷取期間持續顯示狀態與剩餘時間。每次分享仍須符合個別供應商授權。平台若無法可靠辨識來源或提供可見指示，保留 Manual Import、Snapshot 或 Session。各平台的支援證據見 [U31](../units/U31.md)。

## 範圍
P0 spike/開發環境；P1 合成資料 + 真機最小流程；P2 差異化 MVP：Session、偏好、關係事後學習、受控技能更新與模型比較；P3 公開 beta 需合規/安全審核，第三方技能、profiles、BYOK/self-host；P4 Android/desktop、Live、marketplace、on-device decision。無自動發送、無非官方聊天協議、無持續隱性監聽、無心理診斷、無付費系統在 MVP。

U00–U13 保留 MVP 交付基準。完整產品依下列能力階段驗收。單元依賴和準備狀態由 [工作單元索引](../units/index.json) 與 `./dev status` 提供，需求對應契約與 BDD 的入口是 [追蹤表](../specs/traceability.json)。

| 階段 | 單元 | 可驗收的產品能力 |
|---|---|---|
| 核心助理 | U14–U21 | 有範圍和來源的脈絡、可撤銷本機記憶、關係與事後評估、Decision Model、分層 Runtime、受控演化及可組合 Profile |
| 技能生態 | U22–U24 | 宣告式封裝、權限比較、匯入與 Fork、版本與來源、檢索、審核及撤銷 |
| 完整 App | U25–U27 | 日常鍵盤、My Agent／People／Skills／Evolution／Privacy、雙語引導與輔助使用 |
| 原生平台 | U28–U31 | Android、macOS、Windows 及各自可支援的顯式 Live；不支援時保留 Manual Import、Snapshot 或 Session |
| 模型與部署 | U32–U36 | Managed、BYOK、自架、裝置端模型及選用式同步，沿用同一安全契約 |
| 正式交付 | U37–U43 | 安全、全面 AI 評估、效能、監控與復原、商業流程、合規及整體發布驗收 |
| 溝通智慧與 Agent 互通 | U44–U49 | 同一套 Communication Intelligence Core 支援版本化 API、MCP、第三方 Agent 權限、候選 Connector、SDK 和外部 Agent 評估 |

第三方 Agent 在使用者授權的範圍內取得溝通解析、回覆策略與發送前評估。ReplyKit 的差異化假設包含跨聊天平台一致性、本機與自主部署、情境化關係、Outcome Learning 及可回滾的 Skill Evolution。外部介面沿用同一套 Runtime 與 Security Kernel，人類保留訊息發送及權限變更的控制。合作對象包括 Muse、ChatGPT、Hermes 與其他相容客戶端，各平台支援以實測為準。Phase 9 的本機契約與合成評估可在 U43 發布前推進。

## 成效衡量
任務完成時間、修改距離（只限觀察得到且授權）、使用者主觀意圖符合度、解釋有用程度、盲測偏好、保留/刪除理解、模型成本及延遲。對方回覆速度/長度/回覆率不是 reward；實際反應是有偏的觀察，不是因果效果。基準比較：一般 LLM 手動貼上、LLM+skills、決策模型、adaptive。採集真人資料前明確授權與合法依據；優先合成資料。

外部 Agent 評估比較原生 Agent、加入溝通 Prompt、加入 Communication Skills、接入 Core，以及獨立 ReplyKit。每項主張需以凍結資料、消融實驗、真人盲測或獨立的長期觀察驗證，並揭露隱私、延遲、成本及操作負擔。合成演練只驗證流程。見 [U49](../units/U49.md)。

## 商業假設
Community 自架、Free 限量、Pro 個人化/代管、Creator 後續；待訪談、留存與成本驗證。一般使用者不需自架。開源範圍與授權、定價、最小 OS、法律審查尚待決策。
