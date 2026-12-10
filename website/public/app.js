const scenes = {
  plans: {
    title: "週末小聚", contact: "你和 Mina", avatar: "M", color: "mint",
    messages: ["週六還要一起去看展嗎？", "我可以！你想先訂票嗎？", "都可以，你決定就好。"],
    replies: [
      { title: "你想先把行程推進", text: "那我先找週六下午的票，找到合適的時段再傳給你。", reaction: "放心把找票交給你。", tradeoff: "先開始找票，時間仍要再確認。" },
      { title: "你想一起選時段", text: "我先找兩個時段給你選，好嗎？", reaction: "覺得還有說出偏好的空間。", tradeoff: "比較有參與感，但要多來回一次。" },
      { title: "你想確認後再訂票", text: "週六下午你方便嗎？你確認後我再訂。", reaction: "覺得自己有最後決定權。", tradeoff: "避免訂錯時間，但你要等對方回訊。" },
    ],
    readings: [
      { title: "對方願意讓你安排", text: "對方可能對選哪個時段很有彈性。", basis: "「你決定就好」明確把選擇交給你。", uncertainty: "還沒確認他整個下午都有空。" },
      { title: "對方可能還沒想好", text: "有了具體時段之後，對方可能比較容易表達偏好。", basis: "有答應看展，但尚未提到時間。", uncertainty: "看不出對方是否希望你直接買票。" },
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
      { title: "你只需要回報進度", text: "收到，我先保留目前版本，明天再一起確認。", reaction: "放心你已經收到新的安排。", tradeoff: "一句就夠，明天要準備什麼仍未確認。" },
      { title: "你想先釐清會前準備", text: "好，我先暫停修改。明天討論前，有需要我先整理的資料嗎？", reaction: "覺得你有在準備，也可以直接交代重點。", tradeoff: "多一個問題，但有助於安排今天的工作。" },
    ],
    readings: [
      { title: "工作順序變了", text: "對方可能只是請你把修改往後排。", basis: "「先不用改」和「明天」都指向時程。", uncertainty: "訊息裡沒有對提案內容做評價。" },
      { title: "想先對齊方向再動手", text: "對方可能希望一起討論過後才改。", basis: "對方主動提出明天要「碰一下」。", uncertainty: "不知道明天要談哪個部分。" },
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
      { title: "今晚還想聊，但時間未定", text: "謝啦，我忙完再傳訊息問你還醒不醒著。你想先休息也沒關係。", reaction: "感受到你還想聊，也可以先去休息。", tradeoff: "保留今晚的可能，時間還沒有定。" },
      { title: "今晚不行，但想約好下次", text: "我今晚可能趕不上了。你明晚八點有空嗎？我想留點時間跟你聊。", reaction: "感受到你有把通話放在心上。", tradeoff: "有清楚的下次時間，前提是你明晚真的有空。" },
      { title: "你今天太累，想先休息", text: "謝謝你體諒。我今天可能沒力氣講電話，改天我們再聊，好嗎？", reaction: "理解你需要休息，也可能會想知道下次是何時。", tradeoff: "清楚說出自己的狀態，通話時間仍待安排。" },
    ],
    readings: [
      { title: "對方在體諒你", text: "對方可能只是怕你分心，想讓你先把事做完。", basis: "「沒事啦，你忙你的」字面上是接受你還在忙。", uncertainty: "看不出他還打不打算等你。" },
      { title: "也可能有一點失落", text: "對方或許還想通話，只是沒繼續催你。", basis: "他原本先問你今天還有沒有空打電話。", uncertainty: "單靠這句話看不出他真的失望或不開心。" },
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
let questionDraft = "";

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
      <dl class="result-notes">
        <div><dt>可能的感受</dt><dd>${reply.reaction}</dd></div>
        <div><dt>取捨</dt><dd>${reply.tradeoff}</dd></div>
      </dl>
      <button class="small-button" type="button" data-action="copy" data-index="${index}" aria-label="複製並返回：${reply.title}">複製並返回</button>
    </article>`).join("")}</div>`;
}

function readingCards() {
  return `<div class="result-stack">${scene.readings.map((reading) => `
      <article class="result-card">
        <h3>${reading.title}</h3>
        <p class="reading-text">${reading.text}</p>
        <dl class="result-notes">
          <div><dt>文字線索</dt><dd>${reading.basis}</dd></div>
          <div><dt>還不確定</dt><dd>${reading.uncertainty}</dd></div>
        </dl>
      </article>`).join("")}</div>`;
}

function followUpChat() {
  return `
    <div class="ask-scroll">
      <p class="phone-tip ask-tip">這裡預覽對話介面。範例問題有示範回答。</p>
      <div class="follow-up-thread" aria-label="追問對話"></div>
      <div class="follow-up-questions" aria-label="範例追問">
        ${scene.followUps.map(({ question }, index) => !asked.some((turn) => turn.example === index)
          ? `<button class="small-button" type="button" data-action="suggest" data-question-index="${index}">${question}</button>` : "").join("")}
      </div>
    </div>
    <form class="ask-compose">
      <label class="sr-only" for="question">輸入你想問的問題</label>
      <input id="question" type="text" maxlength="160" autocomplete="off" placeholder="問問這段對話…" required>
      <button class="phone-button" type="submit" ${questionDraft.trim() ? "" : "disabled"}>送出</button>
    </form>`;
}

function workspaceScreen() {
  return `
    ${header(scene.title, "back")}
    <div class="tab-list" role="tablist" aria-label="助理功能">
      ${tabs.map(({ id, label }) => `
        <button id="tab-${id}" type="button" role="tab" aria-selected="${id === currentTab}"
          aria-controls="panel-${id}" tabindex="${id === currentTab ? "0" : "-1"}" data-action="tab" data-tab="${id}">${label}</button>`).join("")}
    </div>
    ${tabs.map(({ id }) => `<div class="tab-panel" id="panel-${id}" role="tabpanel"
      aria-labelledby="tab-${id}" tabindex="0" ${id !== currentTab ? "hidden" : ""}>${id === currentTab ?
        ({ reply: replyCards, read: readingCards, ask: followUpChat }[id])() : ""}</div>`).join("")}
  `;
}

function render(focusTarget) {
  phone.dataset.screen = screen;
  phone.innerHTML = { chat: chatScreen, review: reviewScreen, workspace: workspaceScreen }[screen]();
  phone.scrollTop = 0;
  if (screen === "workspace" && currentTab === "ask") {
    phone.querySelector("#question").value = questionDraft;
    const thread = phone.querySelector(".follow-up-thread");
    for (const { question, answer } of asked) {
      const outgoing = document.createElement("p");
      outgoing.className = "message message-outgoing";
      outgoing.textContent = question;
      const incoming = document.createElement("p");
      incoming.className = "message message-incoming";
      incoming.textContent = answer;
      thread.append(outgoing, incoming);
    }
    const area = phone.querySelector(".ask-scroll");
    area.scrollTop = area.scrollHeight;
  }
  const focus = focusTarget && phone.querySelector(focusTarget);
  if (focus) focus.focus({ preventScroll: true });
}

function reset() {
  screen = "chat";
  currentTab = "reply";
  copied = "";
  pasted = "";
  asked = [];
  questionDraft = "";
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
      questionDraft = "";
      render("#tab-reply");
      announce("已確認範例對話。可以切換回覆、理解和追問。");
      break;
    case "tab":
      selectTab(tab);
      break;
    case "suggest":
      questionDraft = scene.followUps[Number(control.dataset.questionIndex)].question;
      phone.querySelector("#question").value = questionDraft;
      phone.querySelector(".ask-compose button").disabled = false;
      phone.querySelector("#question").focus();
      break;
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

phone.addEventListener("input", (event) => {
  if (event.target.id !== "question") return;
  questionDraft = event.target.value;
  phone.querySelector(".ask-compose button").disabled = !questionDraft.trim();
});

phone.addEventListener("submit", (event) => {
  if (!event.target.matches(".ask-compose")) return;
  event.preventDefault();
  const question = questionDraft.trim();
  if (!question || question.length > 160) return;
  const example = scene.followUps.findIndex((item) => question === item.question);
  const answer = scene.followUps[example]?.answer
    ?? "這個問題沒有範例回答。你可以點一個範例問題，試試在同一段對話裡繼續問。";
  asked.push({ question, answer, example });
  questionDraft = "";
  render("#question");
  announce(answer);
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
