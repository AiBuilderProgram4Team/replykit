# ReplyKit 官網

網站包含三組範例聊天。訪客可以試用截圖核對、比較回覆、查看不同解讀及體驗追問介面。範例問題用預設回答呈現，所有輸入留在頁面記憶體。複製和貼上按鈕模擬原聊天室的操作。

[公開 Demo](https://replykit-three.vercel.app/)

## 本機預覽

在 repo 根目錄執行：

```sh
python3 -m http.server 4173 --bind 127.0.0.1 --directory website/public
```

開啟 `http://127.0.0.1:4173`。

## Vercel

匯入 repo 後將 **Root Directory** 設為 `website`。`vercel.json` 會直接提供 `public/` 中的靜態檔案。專案可用 **Other** Framework Preset，不需要建置步驟或環境變數。 [Vercel 靜態網站設定](https://vercel.com/docs/builds/configure-a-build#skip-build-step)

目前公開 Demo 透過 Vercel Drop 上傳 `public/` 內的四個檔案。更新網站時可在 Drop 選擇既有專案 `reply-kit/replykit`。 [Vercel Drop](https://vercel.com/drop)
