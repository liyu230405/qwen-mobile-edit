"""手机图像编辑服务：手机上传图片+指令 -> 转发给本地 ComfyUI(Qwen-Image 2.1) -> 返回结果。

依赖本机已在跑的 ComfyUI (127.0.0.1:8188)。本服务监听 0.0.0.0，
供局域网内(或 Tailscale)的手机访问。

架构整合自 webui/server.py：WebSocket 监听执行进度、会话持久化(sessions.json)、
多轮编辑(在上一轮结果上继续改)。
"""
import asyncio
import io
import json
import math
import random
import re
import shutil
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

import aiohttp
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, Response, StreamingResponse

COMFY_URL = "http://127.0.0.1:8188"
ROOT = Path(__file__).parent
INPUT_DIR = ROOT / "input"
OUTPUT_DIR = ROOT / "output"
STATIC_DIR = ROOT / "mobile_static"
DATA_PATH = ROOT / "mobile_data" / "sessions.json"
NOTIFY_PATH = ROOT / "mobile_data" / "notify.json"  # 推送配置，不存在就不推

UNET = "qwen-image-2.1-UC-Q4_K_M.gguf"
CLIP = "qwen3vl_8b_heretic-Q4_K_M.gguf"
VAE = "qwen_image_2.1_vae_bf16.safetensors"
MAX_REFS = 6  # 角色卡/服装卡会额外带图，节点本身最多支持 16 张

CLIENT_ID = uuid.uuid4().hex
PHASES = {
    "1": "加载模型", "2": "加载文本编码器", "3": "加载 VAE", "4": "编码提示词",
    "6": "采样", "7": "VAE 解码", "8": "保存",
}
PROGRESS: dict[str, dict] = {}          # prompt_id -> live state, filled by the websocket listener
STATS = {"step_sec_per_mpx": None, "decode_sec": 15.0}
LOCK = threading.Lock()
SLOCK = threading.Lock()

app = FastAPI(title="Qwen Image Edit Mobile API")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)


# ---------------- sessions persistence ----------------

def load_sessions() -> dict:
    try:
        return json.loads(DATA_PATH.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError):
        return {}


def save_sessions(sessions: dict) -> None:
    DATA_PATH.parent.mkdir(exist_ok=True)
    tmp = DATA_PATH.with_suffix(".tmp")
    tmp.write_text(json.dumps(sessions, ensure_ascii=False, indent=1), encoding="utf-8")
    tmp.replace(DATA_PATH)


def find_turn(sessions: dict, pid: str):
    for s in sessions.values():
        for t in s["turns"]:
            if t["id"] == pid:
                return s, t
    return None, None


def session_summary(s: dict) -> dict:
    done = [t for t in s["turns"] if t.get("image")]
    return {
        "id": s["id"], "title": s["title"], "updated": s["updated"],
        "count": len(s["turns"]), "thumb": done[-1]["image"] if done else None,
    }


# ---------------- ComfyUI progress (websocket) ----------------

def on_ws_message(msg: dict) -> None:
    t, d = msg.get("type"), msg.get("data", {})
    pid = d.get("prompt_id")
    now = time.time()
    with LOCK:
        st = PROGRESS.get(pid)
        if st is None:
            return
        if t == "executing":
            node = d.get("node")
            if st.get("node") == "7" and node != "7" and st.get("decode_t0"):
                STATS["decode_sec"] = now - st["decode_t0"]
            st["node"] = node
            if node == "6":
                st["steps"] = [now]
            elif node == "7":
                st["decode_t0"] = now
        elif t == "progress" and st.get("node") == "6":
            st.setdefault("steps", []).append(now)
            st["step"] = d["value"]
            if len(st["steps"]) >= 2:
                recent = st["steps"][-6:]
                st["step_sec"] = (recent[-1] - recent[0]) / (len(recent) - 1)
                STATS["step_sec_per_mpx"] = st["step_sec"] / st["mpx"]


async def ws_listener_async():
    while True:
        try:
            async with aiohttp.ClientSession() as s:
                async with s.ws_connect(f"{COMFY_URL.replace('http', 'ws')}/ws?clientId={CLIENT_ID}") as ws:
                    async for m in ws:
                        if m.type == aiohttp.WSMsgType.TEXT:
                            on_ws_message(json.loads(m.data))
        except Exception:
            pass
        await asyncio.sleep(3)


def start_ws_listener_thread():
    def runner():
        asyncio.run(ws_listener_async())
    threading.Thread(target=runner, daemon=True).start()


def eta(st: dict):
    step_sec = st.get("step_sec")
    if step_sec is None and STATS["step_sec_per_mpx"]:
        step_sec = STATS["step_sec_per_mpx"] * st["mpx"]
    if step_sec is None:
        return None
    node = st.get("node")
    if node == "7":
        return max(0.0, STATS["decode_sec"] - (time.time() - st["decode_t0"]))
    if node == "8":
        return 0.0
    done = st.get("step", 0) if node == "6" else 0
    left = (st["total_steps"] - done) * step_sec + STATS["decode_sec"]
    if node == "6" and st.get("steps"):
        left -= min(step_sec, time.time() - st["steps"][-1])
    return max(0.0, left)


# ---------------- ComfyUI HTTP helpers ----------------

def comfy_raw(path: str, data: bytes | None = None, headers: dict | None = None) -> bytes:
    req = urllib.request.Request(COMFY_URL + path, data=data, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.read()
    except urllib.error.HTTPError as exc:
        raise HTTPException(status_code=400, detail=exc.read().decode(errors="replace"))
    except urllib.error.URLError as exc:
        raise HTTPException(status_code=502, detail=f"无法连接本地 ComfyUI: {exc}")


def comfy_json(path: str, payload: dict | None = None) -> dict:
    data = json.dumps(payload).encode() if payload is not None else None
    headers = {"Content-Type": "application/json"} if payload is not None else {}
    return json.loads(comfy_raw(path, data, headers))


def upload_image_to_comfy(filename: str, content: bytes) -> str:
    boundary = uuid.uuid4().hex
    body = (
        f"--{boundary}\r\nContent-Disposition: form-data; name=\"image\"; filename=\"{filename}\"\r\n"
        f"Content-Type: application/octet-stream\r\n\r\n"
    ).encode() + content + (
        f"\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"overwrite\"\r\n\r\ntrue\r\n--{boundary}--\r\n"
    ).encode()
    res = json.loads(
        comfy_raw("/upload/image", body, {"Content-Type": f"multipart/form-data; boundary={boundary}"})
    )
    return res["name"]


def build_workflow(prompt: str, negative: str, width: int, height: int, steps: int, cfg: float,
                    seed: int, ref_resolution: int, ref_names: list[str], size_from_ref: bool,
                    mask_name: str | None = None, denoise: float = 1.0) -> dict:
    wf = {
        "1": {"class_type": "UnetLoaderGGUF", "inputs": {"unet_name": UNET}},
        "2": {"class_type": "CLIPLoaderGGUF", "inputs": {"clip_name": CLIP, "type": "qwen_image"}},
        "3": {"class_type": "VAELoader", "inputs": {"vae_name": VAE}},
        "4": {"class_type": "TextEncodeQwenImage21", "inputs": {
            "clip": ["2", 0], "prompt": prompt, "negative_prompt": negative,
            "resolution": ref_resolution,
        }},
        "5": {"class_type": "EmptyLatentImage", "inputs": {"width": width, "height": height, "batch_size": 1}},
        "6": {"class_type": "KSampler", "inputs": {
            "model": ["1", 0], "positive": ["4", 0], "negative": ["4", 1],
            "latent_image": ["5", 0], "seed": seed, "steps": steps,
            "cfg": cfg, "sampler_name": "euler", "scheduler": "simple", "denoise": denoise,
        }},
        "7": {"class_type": "VAEDecode", "inputs": {"samples": ["6", 0], "vae": ["3", 0]}},
        "8": {"class_type": "SaveImage", "inputs": {"images": ["7", 0], "filename_prefix": "mobile"}},
    }
    if ref_names:
        wf["4"]["inputs"]["vae"] = ["3", 0]
        for i, name in enumerate(ref_names, 1):
            nid = str(100 + i)
            wf[nid] = {"class_type": "LoadImage", "inputs": {"image": name}}
            wf["4"]["inputs"][f"images.image_{i}"] = [nid, 0]
        if size_from_ref:
            wf["6"]["inputs"]["latent_image"] = ["4", 2]
            del wf["5"]
    if mask_name and ref_names:
        # 局部重绘：底图(第 1 张参考图)编码成 latent，只在蒙版白色区域加噪重画，
        # 解码后再按蒙版贴回原图，保证没涂到的地方像素不变。
        wf["110"] = {"class_type": "LoadImageMask", "inputs": {"image": mask_name, "channel": "red"}}
        wf["111"] = {"class_type": "VAEEncode", "inputs": {"pixels": ["101", 0], "vae": ["3", 0]}}
        wf["112"] = {"class_type": "SetLatentNoiseMask", "inputs": {"samples": ["111", 0], "mask": ["110", 0]}}
        wf["6"]["inputs"]["latent_image"] = ["112", 0]
        wf.pop("5", None)
        wf["9"] = {"class_type": "ImageCompositeMasked", "inputs": {
            "destination": ["101", 0], "source": ["7", 0], "x": 0, "y": 0,
            "resize_source": False, "mask": ["110", 0]}}
        wf["8"]["inputs"]["images"] = ["9", 0]
    elif denoise < 1.0 and ref_names:
        # 「更弱」：从第 1 张参考图的 latent 出发，只加部分噪声，保留更多原图
        wf["111"] = {"class_type": "VAEEncode", "inputs": {"pixels": ["101", 0], "vae": ["3", 0]}}
        wf["6"]["inputs"]["latent_image"] = ["111", 0]
        wf.pop("5", None)
    return wf


def ref_target_size(w: int, h: int, resolution: int) -> tuple[int, int]:
    """和 TextEncodeQwenImage21 的缩放公式一致，预先缩好底图和蒙版，节点内就不会再缩放。"""
    ratio = w / h
    tw = round(math.sqrt(resolution * resolution * ratio) / 32) * 32
    th = round(math.sqrt(resolution * resolution / ratio) / 32) * 32
    return max(32, tw), max(32, th)


def prepare_base(base: bytes, resolution: int) -> bytes:
    """把底图预缩到编码节点的目标尺寸，VAEEncode 出来的 latent 才和参考图对齐。"""
    from PIL import Image, ImageOps
    b = ImageOps.exif_transpose(Image.open(io.BytesIO(base))).convert("RGB")
    b = b.resize(ref_target_size(b.width, b.height, resolution), Image.LANCZOS)
    out = io.BytesIO()
    b.save(out, "PNG")
    return out.getvalue()


def rewrite_ref_tags(prompt: str, n_refs: int) -> str:
    """把「图1」「图2」改写成编码器给参考图打的 <image1> 标签，只改有对应图片的编号。"""
    return re.sub(r"图(\d+)", lambda m: f"<image{m.group(1)}>" if 1 <= int(m.group(1)) <= n_refs else m.group(0), prompt)


def prepare_inpaint(base: bytes, mask: bytes, resolution: int) -> tuple[bytes, bytes]:
    from PIL import Image, ImageOps
    # 手机 JPEG 常带 EXIF 方向，App 是按转正后的样子画蒙版的
    b = ImageOps.exif_transpose(Image.open(io.BytesIO(base))).convert("RGB")
    m = Image.open(io.BytesIO(mask)).convert("L")
    size = ref_target_size(b.width, b.height, resolution)
    b = b.resize(size, Image.LANCZOS)
    m = m.resize(size, Image.BILINEAR).point(lambda v: 255 if v >= 128 else 0)
    if m.getbbox() is None:
        raise HTTPException(status_code=400, detail="蒙版是空的，先涂出要改的区域")
    out_b, out_m = io.BytesIO(), io.BytesIO()
    b.save(out_b, "PNG")
    m.convert("RGB").save(out_m, "PNG")
    return out_b.getvalue(), out_m.getvalue()


def image_url(filename: str, subfolder: str = "", img_type: str = "output") -> str:
    q = urllib.parse.urlencode({"filename": filename, "subfolder": subfolder, "type": img_type})
    return f"/api/image?{q}"


# ---------------- status computation (shared by polling) ----------------

def compute_status(pid: str) -> dict:
    hist = comfy_json(f"/history/{pid}")
    entry = hist.get(pid)
    if entry:
        st_info = entry.get("status", {})
        if any(m[0] == "execution_interrupted" for m in st_info.get("messages", [])):
            return {"state": "interrupted"}
        if st_info.get("status_str") == "error":
            msgs = [m[1].get("exception_message", "") for m in st_info.get("messages", []) if m[0] == "execution_error"]
            return {"state": "error", "error": "\n".join(msgs) or "生成失败，看 ComfyUI 终端日志"}
        imgs = [img for out in entry.get("outputs", {}).values() for img in out.get("images", [])]
        if imgs:
            return {"state": "done", "images": [image_url(i["filename"], i.get("subfolder", ""), i.get("type", "output")) for i in imgs]}
        if st_info.get("completed"):
            return {"state": "error", "error": "已结束但没有输出图片(可能被中断)"}

    queue = comfy_json("/queue")
    running = queue.get("queue_running", [])
    if any(item[1] == pid for item in running):
        with LOCK:
            st = PROGRESS.get(pid, {})
            left = eta(st) if st else None
            return {
                "state": "running",
                "phase": PHASES.get(st.get("node"), "准备中"),
                "step": st.get("step", 0),
                "total": st.get("total_steps"),
                "eta": None if left is None else round(left),
            }
    pending = [item[1] for item in queue.get("queue_pending", [])]
    if pid in pending:
        return {"state": "queued", "ahead": pending.index(pid) + len(running)}
    return {"state": "unknown"}


def status_with_session_update(pid: str) -> dict:
    res = compute_status(pid)
    if res["state"] in ("done", "error", "interrupted"):
        with SLOCK:
            sessions = load_sessions()
            _, turn = find_turn(sessions, pid)
            if turn and turn["state"] == "running":
                turn["state"] = res["state"]
                turn["image"] = res.get("images", [None])[0]
                turn["error"] = res.get("error")
                save_sessions(sessions)
                notify_finished(sessions, pid, res["state"], res.get("error"))
    elif res["state"] == "unknown":
        with SLOCK:
            sessions = load_sessions()
            _, turn = find_turn(sessions, pid)
            if turn and turn["state"] == "running" and time.time() - turn["created"] > 30:
                turn["state"], turn["error"] = "error", "ComfyUI 重启过，这一轮的结果丢失了"
                save_sessions(sessions)
                notify_finished(sessions, pid, "error", turn["error"])
                return {"state": "error", "error": turn["error"]}
    return res


# ---------------- 推送（App 被强杀时也能收到） ----------------
# mobile_data/notify.json 示例：
#   {"type": "bark", "url": "https://api.day.app/<你的key>"}
#   {"type": "ntfy", "url": "https://ntfy.sh/<你的topic>"}

def load_notify_config() -> dict | None:
    try:
        cfg = json.loads(NOTIFY_PATH.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError):
        return None
    return cfg if cfg.get("url") and cfg.get("type") in ("bark", "ntfy") else None


def send_push(title: str, body: str) -> None:
    cfg = load_notify_config()
    if not cfg:
        return
    url = cfg["url"].rstrip("/")
    try:
        if cfg["type"] == "bark":
            payload = json.dumps({"title": title, "body": body, "group": "Qwen编辑"}).encode()
            req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})
        else:
            # HTTP 头不能直接放中文，标题走 query 参数
            req = urllib.request.Request(f"{url}?{urllib.parse.urlencode({'title': title})}", data=body.encode())
        urllib.request.urlopen(req, timeout=10).read()
    except Exception as e:
        print(f"[mobile_api] 推送失败: {e}")


def notify_finished(sessions: dict, pid: str, state: str, error: str | None) -> None:
    if state == "interrupted":
        return
    sess, _ = find_turn(sessions, pid)
    title = "图片编辑完成" if state == "done" else "生成出错"
    body = ((sess or {}).get("title") or "") if state == "done" else (error or "未知错误")
    threading.Thread(target=send_push, args=(title, body or title), daemon=True).start()


WATCH_INTERVAL_SEC = 3


def start_finish_watcher_thread():
    """没有任何客户端在问状态时(App 被强杀)，也由服务端自己发现任务结束并推送。"""
    def runner():
        while True:
            time.sleep(WATCH_INTERVAL_SEC)
            try:
                with SLOCK:
                    running = [t["id"] for s in load_sessions().values() for t in s["turns"] if t["state"] == "running"]
                for pid in running:
                    status_with_session_update(pid)
            except Exception:
                pass  # ComfyUI 暂时连不上，下一轮再试
    threading.Thread(target=runner, daemon=True).start()


# ---------------- API ----------------

@app.post("/api/generate")
async def api_generate(
    prompt: str = Form(...),
    negative: str = Form(""),
    width: int = Form(1024),
    height: int = Form(1024),
    steps: int = Form(20),
    cfg: float = Form(1.0),
    seed: int = Form(-1),
    ref_resolution: int = Form(768),
    size_from_ref: bool = Form(True),
    session_id: str = Form(""),
    from_turn: str = Form(""),
    images: list[UploadFile] = File(default=[]),
    mask: UploadFile | None = File(default=None),
    denoise: float = Form(1.0),
    display_prompt: str = Form(""),
    ref_tags: bool = Form(False),
    has_base: bool = Form(True),  # 图1 是不是用户要改的图(否则是卡片带来的人物/服装照片)
):
    denoise = min(1.0, max(0.1, denoise))
    if not prompt.strip():
        raise HTTPException(status_code=400, detail="提示词不能为空")

    ref_names = []
    mask_name = None
    if len(images) > MAX_REFS:
        raise HTTPException(status_code=400, detail=f"参考图最多 {MAX_REFS} 张，这次有 {len(images)} 张")
    imgs = images
    if not has_base and (mask is not None or denoise < 1.0):
        raise HTTPException(status_code=400, detail="局部重绘和调强度需要图1是要改的图")
    if not has_base:
        size_from_ref = False  # 别让输出尺寸跟着卡片照片走
    if mask is not None:
        if not imgs:
            raise HTTPException(status_code=400, detail="局部重绘需要底图")
        base, mbytes = prepare_inpaint(await imgs[0].read(), await mask.read(), ref_resolution)
        tag = uuid.uuid4().hex[:8]
        ref_names.append(upload_image_to_comfy(f"mobile_ref_{tag}.png", base))
        mask_name = upload_image_to_comfy(f"mobile_mask_{tag}.png", mbytes)
        size_from_ref = True
        imgs = imgs[1:]
    elif denoise < 1.0 and imgs:
        ref_names.append(upload_image_to_comfy(f"mobile_ref_{uuid.uuid4().hex[:8]}.png",
                                               prepare_base(await imgs[0].read(), ref_resolution)))
        size_from_ref = True
        imgs = imgs[1:]
    for img in imgs:
        content = await img.read()
        suffix = Path(img.filename or "ref.png").suffix or ".png"
        ref_names.append(upload_image_to_comfy(f"mobile_ref_{uuid.uuid4().hex[:8]}{suffix}", content))

    if seed < 0:
        seed = random.randint(0, 2**32 - 1)

    model_prompt = rewrite_ref_tags(prompt, len(ref_names)) if ref_tags else prompt
    wf = build_workflow(model_prompt, negative, width, height, steps, cfg, seed, ref_resolution, ref_names,
                        size_from_ref, mask_name, denoise)
    res = comfy_json("/prompt", {"prompt": wf, "client_id": CLIENT_ID})
    pid = res.get("prompt_id")
    if not pid:
        raise HTTPException(status_code=502, detail=f"ComfyUI 未返回 prompt_id: {res}")

    mpx = (ref_resolution ** 2 / 1e6) if (ref_names and size_from_ref) else (width * height / 1e6)
    with LOCK:
        PROGRESS[pid] = {"total_steps": steps, "mpx": mpx}

    now = time.time()
    turn = {
        "id": pid, "created": now, "state": "running", "seed": seed, "image": None,
        "prompt": prompt, "negative": negative,
        "display_prompt": display_prompt.strip() or None,  # 展开 @卡片 之前用户写的原文
        "refs": [image_url(n, "", "input") for n in ref_names],
        "mask": image_url(mask_name, "", "input") if mask_name else None,
        "from_turn": from_turn or None,
        "params": {"width": width, "height": height, "steps": steps, "cfg": cfg,
                   "ref_resolution": ref_resolution, "size_from_ref": size_from_ref,
                   "inpaint": mask_name is not None, "denoise": denoise, "ref_tags": ref_tags,
                   "has_base": has_base and bool(ref_names)},
    }
    with SLOCK:
        sessions = load_sessions()
        sid = session_id if session_id in sessions else None
        if sid is None:
            sid = uuid.uuid4().hex[:12]
            title = " ".join((display_prompt.strip() or prompt).split())[:24]
            sessions[sid] = {"id": sid, "title": title, "created": now, "turns": []}
        sessions[sid]["turns"].append(turn)
        sessions[sid]["updated"] = now
        save_sessions(sessions)

    return {"task_id": pid, "prompt_id": pid, "seed": seed, "session_id": sid}


@app.get("/api/status")
async def api_status(id: str):
    return status_with_session_update(id)


WAIT_POLL_SEC = 2
WAIT_KEEPALIVE_SEC = 10
WAIT_MAX_SEC = 2 * 3600
WAIT_COMFY_DOWN_SEC = 600


@app.get("/api/wait")
async def api_wait(id: str):
    """挂住连接直到任务结束才返回最终状态，给 App 的后台下载任务用。
    App 切后台会被 iOS 挂起、轮询停掉；这条连接由系统代管，任务一结束系统就叫醒 App 发通知。
    每 10 秒发一个空格保活，避免空闲超时；JSON 允许前导空白，客户端照常解析。"""
    async def body():
        start = last_beat = time.monotonic()
        down_since = None
        res = {"state": "timeout"}
        yield b" "
        while time.monotonic() - start < WAIT_MAX_SEC:
            try:
                st = await asyncio.to_thread(status_with_session_update, id)
                down_since = None
            except HTTPException:
                st = None  # ComfyUI 暂时连不上，继续等
                down_since = down_since or time.monotonic()
                if time.monotonic() - down_since > WAIT_COMFY_DOWN_SEC:
                    res = {"state": "error", "error": "连不上本地 ComfyUI"}
                    break
            if st and st["state"] in ("done", "error", "interrupted"):
                res = st
                break
            if st and st["state"] == "unknown":
                with SLOCK:
                    _, turn = find_turn(load_sessions(), id)
                if turn is None:
                    res = st
                    break
                if turn["state"] != "running":  # 别的请求已经把这一轮记成结束了
                    res = {"state": turn["state"], "error": turn.get("error")}
                    break
            if time.monotonic() - last_beat >= WAIT_KEEPALIVE_SEC:
                last_beat = time.monotonic()
                yield b" "
            await asyncio.sleep(WAIT_POLL_SEC)
        with SLOCK:
            sess, _ = find_turn(load_sessions(), id)
        if sess:
            res["title"] = sess.get("title")
        yield json.dumps(res, ensure_ascii=False).encode()

    return StreamingResponse(body(), media_type="application/json")


@app.get("/api/sessions")
async def api_sessions():
    with SLOCK:
        items = [session_summary(s) for s in load_sessions().values()]
    return sorted(items, key=lambda x: x["updated"], reverse=True)


@app.get("/api/session")
async def api_session(id: str):
    with SLOCK:
        sess = load_sessions().get(id)
    if sess is None:
        raise HTTPException(status_code=404, detail="会话不存在")
    return sess


@app.post("/api/session/delete")
async def api_session_delete(payload: dict):
    with SLOCK:
        sessions = load_sessions()
        sessions.pop(payload["id"], None)
        save_sessions(sessions)
    return {"ok": True}


@app.post("/api/session/rename")
async def api_session_rename(payload: dict):
    with SLOCK:
        sessions = load_sessions()
        if payload["id"] not in sessions:
            raise HTTPException(status_code=404, detail="会话不存在")
        sessions[payload["id"]]["title"] = payload["title"].strip()[:60] or "未命名"
        save_sessions(sessions)
    return {"ok": True}


@app.post("/api/interrupt")
async def api_interrupt():
    comfy_raw("/interrupt", b"{}", {"Content-Type": "application/json"})
    return {"ok": True}


@app.get("/api/image")
async def api_image(filename: str, subfolder: str = "", type: str = "output"):
    q = urllib.parse.urlencode({"filename": filename, "subfolder": subfolder, "type": type})
    data = comfy_raw("/view?" + q)
    return Response(content=data, media_type="image/png")


@app.get("/", response_class=HTMLResponse)
async def index():
    html_path = STATIC_DIR / "index.html"
    return HTMLResponse(html_path.read_text(encoding="utf-8"))


@app.on_event("startup")
async def on_startup():
    start_ws_listener_thread()
    start_finish_watcher_thread()
