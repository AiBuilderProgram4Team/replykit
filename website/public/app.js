const scenes = {
  plans: {
    title: "週末小聚", contact: "你和 Mina", avatar: "M", color: "mint",
    messages: ["週六還要一起去看展嗎？", "我可以！你想先訂票嗎？", "都可以，你決定就好。"],
    replies: [
      { title: "幫忙把事情定下來", text: "那我先看週六下午的票，找到合適的時間再傳給你。", reaction: "對方知道你會接下安排，又保留確認的空間。" },
      { title: "留一點空間給對方", text: "好呀，我先選一個時段。你如果有比較想去的時間，也跟我說！", reaction: "對方會有機會補充偏好，聽起來比較像一起決定。" },
      { title: "先確認時間再買票", text: "我來看看票。週六下午對你方便嗎？你說 OK 我再訂。", reaction: "讓對方清楚知道你會等確認後才買票。" },
    ],
    readings: [
      { title: "對方可能真的都可以", text: "「你決定就好」把選擇交給你，暫時沒有對時間或訂票提出條件。" },
      { title: "也可能只是還沒想好", text: "對方沒有選時段。你可以先提一個選項，讓對方更容易表達偏好。" },
    ],
    followUps: [
      { question: "我會不會太快做決定？", answer: "可以先提出週六下午，把訂票留到對方確認之後。這樣有進度，也留了調整的空間。" },
      { question: "可以回得更像朋友嗎？", answer: "可以試試「好呀，我先瞄一下票！你有想去的時段再跟我說～」語氣比直接宣布時間更輕鬆。" },
    ],
  },
  work: {
    title: "提案討論", contact: "你和 Alex", avatar: "A", color: "lavender",
    messages: ["我把更新版提案放到資料夾了。", "收到，我晚一點看。", "這份先不用改，明天我們再碰一下。"],
    replies: [
      { title: "簡單確認收到", text: "收到，我先保留目前版本，明天再一起確認。", reaction: "對方可以放心你會先停在目前版本。" },
      { title: "先釐清明天的準備", text: "好，我先暫停修改。明天討論前，有需要我先整理的資料嗎？", reaction: "顯得有準備，也讓對方容易補充期望。" },
    ],
    readings: [
      { title: "很可能是調整工作順序", text: "「先」和「明天」都指向時程，訊息沒有評價提案內容。" },
      { title: "對方可能想先對齊方向", text: "提到要「碰一下」，可能是希望一起討論後再修改。具體要改什麼還不知道。" },
    ],
    followUps: [
      { question: "要現在追問原因嗎？", answer: "如果不影響今天的工作，先回覆你收到並暫停修改就夠了。如果有截止時間，補問哪個項目要優先處理即可。" },
      { question: "我想回得更俐落。", answer: "試試「收到，我先保留目前版本，明天一起確認。」一句話交代你會怎麼做。" },
    ],
  },
  friend: {
    title: "夜晚閒聊", contact: "你和小宇", avatar: "宇", color: "peach",
    messages: ["今天還有空打電話嗎？", "我可能會晚一點，還在忙。", "沒事啦，你忙你的。"],
    replies: [
      { title: "溫柔地接住對方", text: "謝謝你等我。今天可能會有點晚，如果你想休息，我們明天再聊也可以。", reaction: "對方可能感受到你有在意，也可以自在地選時間。" },
      { title: "給一個明確的替代時間", text: "我今天會晚一點。明天晚上八點有空嗎？我想好好跟你聊。", reaction: "對方知道你還想聊，並有具體時間可以回應。" },
    ],
    readings: [
      { title: "對方可能是在體諒你", text: "從字面看，「你忙你的」是讓你先處理手上的事。" },
      { title: "對方也可能有一點失落", text: "對方原本主動約電話。這個解讀有可能，但單靠這句話看不出確切情緒。" },
    ],
    followUps: [
      { question: "怎麼回才不會像在敷衍？", answer: "把「我還想跟你聊」說清楚，再給一個能做到的替代時間。比只回「等等再說」更有方向。" },
      { question: "如果我今晚真的沒空？", answer: "直接說今天趕不上，再問對方明天是否方便。給得出時間，就不必承諾今晚回電。" },
    ],
  },
};

const tabs = [
  { id: "reply", label: "回覆" },
  { id: "read", label: "理解" },
  { id: "draft", label: "草稿" },
  { id: "ask", label: "追問" },
];

const phone = document.querySelector("#phone-content");
const caption = document.querySelector(".scene-picker");
const announcer = document.querySelector("#demo-status");

let scene = scenes.plans;
let screen = "chat";
let currentTab = "reply";
let copied = "";
let pasted = "";
let asked = [];

function announce(message) {
  announcer.textContent = message;
}

function chatScreen() {
  return `
    <div class="conversation-head">
      <span class="avatar avatar-${scene.color}" aria-hidden="true">${scene.avatar}</span>
      <div><strong id="phone-title" tabindex="-1">${scene.title}</strong><small>${scene.contact}</small></div>
    </div>
    <p class="chat-time">今天 14:28</p>
    <div class="thread">
      ${scene.messages.map((message, index) => `<p class="message message-${index === 1 ? "outgoing" : "incoming"}">${message}</p>`).join("")}
    </div>
    ${pasted ? `<div class="paste-preview"><label for="pasted-draft">已貼上 · 尚未送出</label><textarea id="pasted-draft" rows="2" readonly>${pasted}</textarea></div>` : ""}
    ${copied ? `
      <div class="phone-share phone-share-copy">
        <div class="share-title"><span class="copy-symbol" aria-hidden="true">✓</span><strong>已複製建議</strong></div>
        <button class="phone-button" type="button" data-action="paste">貼回聊天 <span aria-hidden="true">↵</span></button>
      </div>` : `
      <div class="phone-share">
        <div class="share-title"><img src="/replykit-icon.png" width="27" height="27" alt=""><strong>ReplyKit 截圖助理</strong></div>
        <p>一起想想，這句話怎麼接。</p>
        <button class="phone-button" type="button" data-action="review">分享截圖 <span aria-hidden="true">↗</span></button>
      </div>`}
  `;
}

function header(label, action) {
  return `<div class="assistant-head">
    <button class="phone-back" type="button" data-action="${action}" aria-label="返回聊天">‹</button>
    <div><img src="/replykit-icon.png" width="23" height="23" alt=""><strong id="phone-title" tabindex="-1">${label}</strong></div>
    <button class="text-button" type="button" data-action="reset">重玩</button>
  </div>`;
}

function reviewScreen() {
  return `
    ${header("核對截圖", "back")}
    <div class="review-body">
      <p class="phone-eyebrow">辨識文字</p>
      <div class="excerpt">${scene.messages.map((message, index) => `<p><b>${index === 1 ? "你" : "對方"}</b> ${message}</p>`).join("")}</div>
      <p class="phone-tip">請確認要使用這段範例文字。</p>
      <button class="phone-button" type="button" data-action="confirm">確認這段對話 <span aria-hidden="true">↗</span></button>
    </div>`;
}

function replyCards() {
  return `<div class="result-stack">${scene.replies.map((reply, index) => `
    <article class="result-card">
      <h3>${reply.title}</h3>
      <p class="suggested-text">${reply.text}</p>
      <p class="reaction"><b>對方可能會覺得</b> ${reply.reaction}</p>
      <button class="small-button" type="button" data-action="copy" data-index="${index}" aria-label="複製並返回：${reply.title}">複製並返回</button>
    </article>`).join("")}</div>`;
}

function readingCards() {
  return `<p class="phone-tip reading-tip">這些是可能的解讀，真正的意思仍需要確認。</p>
    <div class="result-stack">${scene.readings.map((reading) => `
      <article class="result-card">
        <h3>${reading.title}</h3>
        <p>${reading.text}</p>
      </article>`).join("")}</div>`;
}

function draftCard() {
  return `<article class="result-card draft-card">
    <h3>可直接貼上的草稿</h3>
    <p class="suggested-text">${scene.replies[0].text}</p>
    <button class="small-button" type="button" data-action="copy" data-index="0">複製並返回</button>
    <p class="phone-tip">回到聊天室後，可以改成自己的語氣。</p>
  </article>`;
}

function followUpChat() {
  return `
    <p class="phone-tip">點一個範例問題，預覽與助理來回討論。</p>
    ${asked.length ? `<div class="follow-up-thread">
      ${asked.map((index) => `<p class="message message-outgoing">${scene.followUps[index].question}</p><p class="message message-incoming">${scene.followUps[index].answer}</p>`).join("")}
    </div>` : ""}
    <div class="follow-up-questions" aria-label="範例追問">
      ${scene.followUps.map(({ question }, index) => !asked.includes(index) ? `<button class="small-button" type="button" data-action="ask" data-index="${index}">${question} <span aria-hidden="true">↗</span></button>` : "").join("")}
    </div>`;
}

function workspaceScreen() {
  return `
    ${header("ReplyKit 助理", "back")}
    <div class="tab-list" role="tablist" aria-label="助理功能">
      ${tabs.map(({ id, label }) => `
        <button id="tab-${id}" type="button" role="tab" aria-selected="${id === currentTab}"
          aria-controls="panel-${id}" tabindex="${id === currentTab ? "0" : "-1"}" data-action="tab" data-tab="${id}">${label}</button>`).join("")}
    </div>
    ${tabs.map(({ id }) => `<div class="tab-panel" id="panel-${id}" role="tabpanel"
      aria-labelledby="tab-${id}" tabindex="0" ${id !== currentTab ? "hidden" : ""}>${id === currentTab ?
        ({ reply: replyCards, read: readingCards, draft: draftCard, ask: followUpChat }[id])() : ""}</div>`).join("")}
  `;
}

function render(focusTarget) {
  phone.dataset.screen = screen;
  phone.innerHTML = { chat: chatScreen, review: reviewScreen, workspace: workspaceScreen }[screen]();
  phone.scrollTop = 0;
  const focus = focusTarget && phone.querySelector(focusTarget);
  if (focus) focus.focus({ preventScroll: true });
}

function reset() {
  screen = "chat";
  currentTab = "reply";
  copied = "";
  pasted = "";
  asked = [];
}

function selectTab(id) {
  if (!tabs.some((tab) => tab.id === id)) return;
  currentTab = id;
  render(`#tab-${id}`);
}

phone.addEventListener("click", (event) => {
  const control = event.target.closest("button[data-action]");
  if (!control) return;
  const { action, tab, index } = control.dataset;
  switch (action) {
    case "review":
      screen = "review";
      render("#phone-title");
      break;
    case "confirm":
      screen = "workspace";
      currentTab = "reply";
      asked = [];
      render("#tab-reply");
      announce("已確認範例對話。可以切換回覆、理解、草稿和追問。");
      break;
    case "tab":
      selectTab(tab);
      break;
    case "ask": {
      const question = Number(index);
      if (!scene.followUps[question] || asked.includes(question)) return;
      asked.push(question);
      render("#panel-ask");
      phone.querySelector(".follow-up-thread").scrollTop = phone.querySelector(".follow-up-thread").scrollHeight;
      announce("已顯示範例追問回覆。");
      break;
    }
    case "copy": {
      const reply = scene.replies[Number(index)];
      if (!reply) return;
      copied = reply.text;
      screen = "chat";
      render('[data-action="paste"]');
      announce("已複製範例回覆，可以貼回對話。");
      break;
    }
    case "paste":
      pasted = copied;
      copied = "";
      render("#pasted-draft");
      announce("已貼上範例草稿，尚未送出。");
      break;
    case "reset":
      reset();
      render('[data-action="review"]');
      announce("已重新開始預覽。");
      break;
    case "back":
      screen = "chat";
      render('[data-action="review"]');
      break;
  }
});

phone.addEventListener("keydown", (event) => {
  if (!event.target.matches('[role="tab"]')) return;
  const index = tabs.findIndex((tab) => tab.id === currentTab);
  const next = {
    ArrowLeft: (index + tabs.length - 1) % tabs.length,
    ArrowRight: (index + 1) % tabs.length,
    Home: 0,
    End: tabs.length - 1,
  }[event.key];
  if (next === undefined) return;
  event.preventDefault();
  selectTab(tabs[next].id);
});

caption.addEventListener("click", (event) => {
  const control = event.target.closest("button[data-scene]");
  if (!control || !Object.hasOwn(scenes, control.dataset.scene)) return;
  if (control.getAttribute("aria-pressed") === "true") return;
  scene = scenes[control.dataset.scene];
  for (const button of caption.querySelectorAll("button")) {
    button.setAttribute("aria-pressed", String(button === control));
  }
  reset();
  render();
  announce(`已切換到${scene.title}的範例對話。`);
});
