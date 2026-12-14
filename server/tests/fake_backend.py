"""UI 测试用:真的 mobile_api 路由,只把 ComfyUI 换成假的(提交后约 2 秒出一张图)。
用法: 在装好 ComfyUI 依赖的 Python 环境里执行 python server/tests/fake_backend.py  (监听 127.0.0.1:8189)
所有提交过的工作流写到 /tmp/fake_prompts.jsonl,测试结束后检查。"""
import io, json, sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mobile_api as m
from PIL import Image

m.DATA_PATH = Path("/tmp/fake_sessions.json")
m.NOTIFY_PATH = Path("/tmp/fake_notify_none.json")
LOG = Path("/tmp/fake_prompts.jsonl")
JOBS, FILES = {}, {}

def png(color, size=(512, 512)):
    b = io.BytesIO(); Image.new("RGB", size, color).save(b, "PNG"); return b.getvalue()

def upload(name, content):
    FILES[name] = content
    return name

def comfy_json(path, payload=None):
    if path == "/prompt":
        pid = f"fake{len(JOBS) + 1}"
        JOBS[pid] = time.time()
        with LOG.open("a") as f:
            f.write(json.dumps({"pid": pid, "workflow": payload["prompt"]}, ensure_ascii=False) + "\n")
        return {"prompt_id": pid}
    if path.startswith("/history/"):
        pid = path.split("/")[-1]
        if pid in JOBS and time.time() - JOBS[pid] > 2:
            name = f"out_{pid}.png"
            FILES[name] = png((40 * len(JOBS) % 255, 120, 200))
            return {pid: {"status": {"status_str": "success", "completed": True, "messages": []},
                          "outputs": {"8": {"images": [{"filename": name, "subfolder": "", "type": "output"}]}}}}
        return {}
    if path == "/queue":
        running = [[0, p] for p, t in JOBS.items() if time.time() - t <= 2]
        return {"queue_running": running, "queue_pending": []}
    return {}

def comfy_raw(path, data=None, headers=None):
    if path.startswith("/view?"):
        import urllib.parse
        q = urllib.parse.parse_qs(path[6:])
        return FILES.get(q["filename"][0], png("gray"))
    return b"{}"

m.comfy_json, m.comfy_raw, m.upload_image_to_comfy = comfy_json, comfy_raw, upload
m.start_ws_listener_thread = lambda: None

if __name__ == "__main__":
    for p in (m.DATA_PATH, LOG):
        p.unlink(missing_ok=True)
    import uvicorn
    uvicorn.run(m.app, host="127.0.0.1", port=8189, log_level="warning")
