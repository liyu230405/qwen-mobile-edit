"""远程启动器(Windows 版):手机喊一声,把 ComfyUI + mobile_api 拉起来。

只用标准库,常驻在任务计划程序里,几乎不会崩。本身不加载模型、不转发生图
请求,只负责看端口在不在、不在就拉起对应的 bat。监听 0.0.0.0:8190。

放在 ComfyUI_windows_portable\\ComfyUI\\ 目录下,和 main.py 同级。
"""
import json
import socket
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).parent
LOG_DIR = ROOT / "logs"
LOG_DIR.mkdir(exist_ok=True)

SERVICES = {
    # start_qwen.bat 在 ComfyUI_windows_portable\ 根目录(和 python_embeded\ 同级),
    # 不是和本文件一起放在 ComfyUI\ 子目录下,所以要往上一级找。
    "comfyui": {"port": 8188, "script": ROOT.parent / "start_qwen.bat", "cwd": ROOT.parent, "log": LOG_DIR / "comfyui.log"},
    "mobile_api": {"port": 8189, "script": ROOT / "start_mobile_api.bat", "cwd": ROOT, "log": LOG_DIR / "mobile_api.log"},
}

CREATE_NEW_PROCESS_GROUP = 0x00000200
DETACHED_PROCESS = 0x00000008


def port_open(port: int, host: str = "127.0.0.1", timeout: float = 1.0) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def start_service(name: str, info: dict) -> str:
    if port_open(info["port"]):
        return "already_running"
    log_fh = open(info["log"], "a")
    subprocess.Popen(
        ["cmd.exe", "/c", str(info["script"])],
        cwd=info["cwd"],
        stdout=log_fh,
        stderr=log_fh,
        stdin=subprocess.DEVNULL,
        creationflags=CREATE_NEW_PROCESS_GROUP | DETACHED_PROCESS,
    )
    return "starting"


class Handler(BaseHTTPRequestHandler):
    def _send_json(self, obj: dict, code: int = 200) -> None:
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/status":
            self._send_json({name: port_open(info["port"]) for name, info in SERVICES.items()})
        else:
            self._send_json({"error": "not found"}, 404)

    def do_POST(self):
        if self.path == "/start":
            result = {name: start_service(name, info) for name, info in SERVICES.items()}
            self._send_json(result)
        else:
            self._send_json({"error": "not found"}, 404)

    def log_message(self, fmt, *args):
        pass


def main():
    if sys.platform != "win32":
        raise SystemExit("这是 Windows 版启动器,Mac 上请用 ComfyUI/qwen_launcher.py")
    server = ThreadingHTTPServer(("0.0.0.0", 8190), Handler)
    server.serve_forever()


if __name__ == "__main__":
    main()
