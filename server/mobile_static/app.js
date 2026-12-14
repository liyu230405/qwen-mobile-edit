const $ = (id) => document.getElementById(id);
const API = location.origin;
const MAX_REFS = 3;
const refs = [];            // {name, data(dataURL)}
let session = null;         // 当前打开的会话对象,null = 新对话
let pendingFrom = null;     // 下一次生成要基于哪一轮(多轮编辑)
let polling = null;

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
}
function ago(t) {
  const s = Date.now() / 1000 - t;
  if (s < 60) return "刚刚";
  if (s < 3600) return `${Math.floor(s / 60)} 分钟前`;
  if (s < 86400) return `${Math.floor(s / 3600)} 小时前`;
  const d = new Date(t * 1000);
  return `${d.getMonth() + 1}月${d.getDate()}日`;
}
function fmt(sec) { return sec >= 60 ? `${Math.floor(sec / 60)}分${sec % 60}秒` : `${sec}秒`; }

// ---------------- 参考图(拍照/选图/上传区) ----------------

function addFiles(files) {
  for (const f of files) {
    if (!f.type.startsWith("image/") || refs.length >= MAX_REFS) continue;
    const reader = new FileReader();
    reader.onload = () => { refs.push({ name: f.name || "photo.png", data: reader.result }); renderRefs(); };
    reader.readAsDataURL(f);
  }
}
function renderRefs() {
  const row = $("refsRow");
  row.innerHTML = "";
  refs.forEach((r, i) => {
    const fig = el("figure");
    const img = Object.assign(el("img"), { src: r.data, alt: `参考图 ${i + 1}` });
    const btn = Object.assign(el("button"), { textContent: "×" });
    btn.onclick = () => { refs.splice(i, 1); renderRefs(); };
    fig.append(img, btn);
    row.appendChild(fig);
  });
}
$("cameraBtn").onclick = () => $("fileCamera").click();
$("galleryBtn").onclick = () => $("fileGallery").click();
$("fileCamera").onchange = (e) => { addFiles(e.target.files); e.target.value = ""; };
$("fileGallery").onchange = (e) => { addFiles(e.target.files); e.target.value = ""; };

function size() {
  return $("presetSize").value.split("x").map(Number);
}

// ---------------- 历史对话 ----------------

async function loadSessions() {
  const list = await (await fetch(`${API}/api/sessions`)).json();
  const box = $("sessionsList");
  box.innerHTML = "";
  if (!list.length) { box.appendChild(el("div", "sess-item", "还没有历史对话")); return; }
  for (const s of list) {
    const item = el("div", "sess-item" + (session && s.id === session.id ? " active" : ""));
    const thumb = s.thumb ? Object.assign(el("img"), { src: API + s.thumb, alt: "" }) : el("div", "noimg");
    const meta = el("div", "meta");
    meta.append(el("div", "t", s.title), el("div", "s", `${s.count} 轮 · ${ago(s.updated)}`));
    const ops = el("div", "ops");
    const ren = el("button", "", "✎");
    const del = el("button", "", "🗑");
    ren.onclick = async (e) => {
      e.stopPropagation();
      const title = window.prompt("新名字", s.title);
      if (!title) return;
      await fetch(`${API}/api/session/rename`, { method: "POST", body: JSON.stringify({ id: s.id, title }) });
      if (session?.id === s.id) { session.title = title; $("chatTitle").textContent = title; }
      loadSessions();
    };
    del.onclick = async (e) => {
      e.stopPropagation();
      if (!confirm(`删除对话「${s.title}」？图片文件会保留。`)) return;
      await fetch(`${API}/api/session/delete`, { method: "POST", body: JSON.stringify({ id: s.id }) });
      if (session?.id === s.id) newChat();
      loadSessions();
    };
    ops.append(ren, del);
    item.append(thumb, meta, ops);
    item.onclick = () => { openSession(s.id); closeSessionsPanel(); };
    box.appendChild(item);
  }
}

function openSessionsPanel() { $("sessionsPanel").classList.add("open"); loadSessions(); }
function closeSessionsPanel() { $("sessionsPanel").classList.remove("open"); }
$("menuBtn").onclick = openSessionsPanel;
$("sessionsPanel").onclick = (e) => { if (e.target.id === "sessionsPanel") closeSessionsPanel(); };
$("newChatBtn").onclick = () => { newChat(); closeSessionsPanel(); };

function newChat() {
  clearInterval(polling);
  busy(false);
  session = null;
  pendingFrom = null;
  refs.length = 0;
  renderRefs();
  $("promptInput").value = "";
  $("promptInput").placeholder = "描述想要的画面,或者想怎么改这张图";
  $("chatTitle").textContent = "新对话";
  $("chat").innerHTML = "";
  $("emptyHint") || ($("chat").appendChild(el("div", "", "")));
  $("chat").innerHTML = '<div id="emptyHint">拍照或选图,写下想怎么改,开始第一轮</div>';
  setStatus("");
}

async function openSession(id) {
  clearInterval(polling);
  busy(false);
  session = await (await fetch(`${API}/api/session?id=${id}`)).json();
  pendingFrom = null;
  refs.length = 0;
  renderRefs();
  $("promptInput").value = "";
  $("chatTitle").textContent = session.title;
  renderChat();
  const last = session.turns[session.turns.length - 1];
  if (last?.state === "running") { busy(true); poll(last.id, last.seed, last.created * 1000); }
  else setStatus("");
}

// ---------------- 对话轮次渲染 ----------------

function renderChat() {
  const chat = $("chat");
  chat.innerHTML = "";
  if (!session || !session.turns.length) {
    chat.innerHTML = '<div id="emptyHint">拍照或选图,写下想怎么改,开始第一轮</div>';
    return;
  }
  session.turns.forEach((t, i) => chat.appendChild(renderTurn(t, i + 1)));
  chat.lastElementChild?.scrollIntoView({ block: "end" });
}

function renderTurn(t, round) {
  const box = el("div", "turn");
  box.dataset.id = t.id;
  const ask = el("div", "ask");
  ask.appendChild(el("div", "", t.prompt));
  if (t.refs?.length) {
    const r = el("div", "refs");
    t.refs.forEach((u, i) => r.appendChild(Object.assign(el("img"), { src: API + u, alt: `参考图 ${i + 1}` })));
    ask.appendChild(r);
  }
  const fromIdx = t.from_turn ? session.turns.findIndex((x) => x.id === t.from_turn) : -1;
  const pp = t.params || {};
  ask.appendChild(el("div", "info",
    `第 ${round} 轮${fromIdx >= 0 ? ` · 基于第 ${fromIdx + 1} 轮` : ""} · ${pp.steps} 步 · 种子 ${t.seed}`));
  box.appendChild(ask);

  const out = el("div", "out");
  if (t.image) {
    const img = Object.assign(el("img"), { src: API + t.image, alt: `第 ${round} 轮结果` });
    const act = el("div", "actions");
    const edit = el("button", "primary", "继续改这张图");
    const save = el("button", "", "保存到手机");
    const reuse = el("button", "", "复用参数");
    edit.onclick = () => useAsRef(t, round, true);
    save.onclick = () => saveToDevice(API + t.image, `qwen_round${round}.png`);
    reuse.onclick = () => reuseParams(t);
    act.append(edit, save, reuse);
    out.append(img, act);
  } else if (t.state === "error") {
    out.appendChild(el("div", "err", "出错:" + (t.error || "未知错误")));
  } else {
    const bar = el("div", "progress-bar");
    bar.appendChild(el("div", "fill"));
    bar.dataset.turnId = t.id;
    out.appendChild(el("div", "hint", "生成中…"));
    out.appendChild(bar);
  }
  box.appendChild(out);
  return box;
}

async function useAsRef(t, round, replace) {
  const blob = await (await fetch(API + t.image)).blob();
  const data = await new Promise((res) => {
    const fr = new FileReader();
    fr.onload = () => res(fr.result);
    fr.readAsDataURL(blob);
  });
  if (replace) refs.length = 0;
  refs.unshift({ name: `round${round}.png`, data });
  pendingFrom = t.id;
  renderRefs();
  $("promptInput").value = "";
  $("promptInput").placeholder = `已载入第 ${round} 轮结果,写下要怎么改,例如:把背景换成海边`;
  $("promptInput").focus();
  $("sizeFromRef").checked = true;
  setStatus(`已载入第 ${round} 轮结果,输入修改要求后点「生成」`);
  $("chat").scrollTo({ top: $("chat").scrollHeight, behavior: "smooth" });
}

function reuseParams(t) {
  const p = t.params || {};
  $("promptInput").value = t.prompt;
  $("stepsInput").value = p.steps || 20;
  $("seedInput").value = t.seed;
  const key = `${p.width}x${p.height}`;
  const opt = [...$("presetSize").options].find((o) => o.value === key);
  if (opt) $("presetSize").value = key;
  setStatus("已填入这一轮的提示词、参数和种子");
}

// ---------------- 保存到手机 ----------------

async function saveToDevice(url, filename) {
  try {
    const blob = await (await fetch(url)).blob();
    const file = new File([blob], filename, { type: blob.type || "image/png" });
    if (navigator.canShare && navigator.canShare({ files: [file] })) {
      await navigator.share({ files: [file] });
      return;
    }
  } catch (e) {
    // share 被取消或不支持,走下载兜底
  }
  const blobUrl = URL.createObjectURL(await (await fetch(url)).blob());
  const a = Object.assign(el("a"), { href: blobUrl, download: filename });
  document.body.appendChild(a);
  a.click();
  a.remove();
  setStatus("已触发保存,在分享面板选「存储图像」即可保存到相册");
}

// ---------------- 生成 / 状态轮询 ----------------

function setStatus(text, err = false) {
  $("statusLine").textContent = text;
  $("statusLine").style.color = err ? "#ff6b6b" : "#999";
}
function busy(on) {
  $("goBtn").disabled = on;
  $("stopBtn").style.display = on ? "block" : "none";
  $("stopHeaderBtn").style.display = on ? "block" : "none";
}

$("goBtn").onclick = async () => {
  const prompt = $("promptInput").value.trim();
  if (!prompt) { setStatus("写一句提示词", true); return; }
  const [width, height] = size();
  const steps = +$("stepsInput").value || 20;
  const seed = $("seedInput").value === "" ? -1 : +$("seedInput").value;

  const form = new FormData();
  form.append("prompt", prompt);
  form.append("width", width);
  form.append("height", height);
  form.append("steps", steps);
  form.append("seed", seed);
  form.append("ref_resolution", 768);
  form.append("size_from_ref", $("sizeFromRef").checked);
  if (session?.id) form.append("session_id", session.id);
  if (refs.length && pendingFrom) form.append("from_turn", pendingFrom);

  for (const r of refs) {
    const blob = await (await fetch(r.data)).blob();
    form.append("images", blob, r.name);
  }

  busy(true);
  setStatus("提交中…");
  try {
    const res = await fetch(`${API}/api/generate`, { method: "POST", body: form });
    const j = await res.json();
    if (!res.ok) throw new Error(j.detail || "提交失败");
    session = await (await fetch(`${API}/api/session?id=${j.session_id}`)).json();
    $("chatTitle").textContent = session.title;
    pendingFrom = null;
    renderChat();
    poll(j.task_id, j.seed, Date.now());
  } catch (e) {
    setStatus("失败:" + e.message, true);
    busy(false);
  }
};

$("stopBtn").onclick = $("stopHeaderBtn").onclick = () => fetch(`${API}/api/interrupt`, { method: "POST", body: "{}" });

function poll(id, seed, t0) {
  clearInterval(polling);
  const sid = session.id;
  polling = setInterval(async () => {
    const sec = Math.round((Date.now() - t0) / 1000);
    const clock = `${Math.floor(sec / 60)}分${sec % 60}秒`;
    try {
      const j = await (await fetch(`${API}/api/status?id=${id}`)).json();
      if (session?.id !== sid) return clearInterval(polling);

      if (j.state === "done" || j.state === "error") {
        clearInterval(polling);
        busy(false);
        session = await (await fetch(`${API}/api/session?id=${sid}`)).json();
        renderChat();
        loadSessions();
        if (j.state === "done") setStatus(`完成 · 用时 ${clock} · 种子 ${seed}`);
        else setStatus("出错:" + j.error, true);
      } else if (j.state === "queued") {
        setStatus(`排队中(前面还有 ${j.ahead} 个) · ${clock}`);
      } else if (j.state === "running") {
        const stepsText = j.phase === "采样" ? ` ${j.step}/${j.total} 步` : "";
        const left = j.eta == null ? "剩余时间估算中…" : `预计还需 ${fmt(j.eta)}`;
        setStatus(`${j.phase}${stepsText} · ${left} · 已用 ${clock}`);
        const frac = j.total ? (j.phase === "采样" ? j.step / j.total : ["VAE 解码", "保存"].includes(j.phase) ? 1 : 0) : 0;
        const bar = document.querySelector(`.progress-bar[data-turn-id="${id}"] .fill`);
        if (bar) bar.style.width = `${Math.round(frac * 100)}%`;
      } else {
        setStatus(`等待中… ${clock}`);
      }
    } catch (e) {
      setStatus("查询状态失败:" + e.message, true);
    }
  }, 2000);
}

loadSessions();
