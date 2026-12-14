# QwenMobileEdit 手机远程起服务：原理与 Windows 移植

> 依据 2026-11-14 Mac 上实际在跑的文件整理：
> `~/Library/LaunchAgents/com.liyu.qwen-launcher.plist`、`ComfyUI/qwen_launcher.py`、`ComfyUI/start_mac.sh`、`ComfyUI/start_mobile_api.sh`、`ComfyUI/mobile_api.py`、`QwenMobileEditApp/QwenMobileEdit/APIClient.swift`。
> Windows 部分是按代码推出来的移植方案，还没在你的 Windows 笔记本上实测。

## 1. 整体结构：三个进程，三个端口

| 进程 | 端口 | 监听地址 | 作用 | 谁拉起它 |
|---|---|---|---|---|
| 启动器 `qwen_launcher.py` | 8190 | `0.0.0.0` | 只看端口、拉进程，不加载模型 | 开机/登录时由 launchd 拉起，挂了自动重启 |
| ComfyUI `main.py` | 8188 | `127.0.0.1` | 真正跑 Qwen-Image 模型 | 启动器 |
| 转发服务 `mobile_api.py`（uvicorn） | 8189 | `0.0.0.0` | 手机 App 的 API：上传图、提交任务、查进度、会话 | 启动器 |

手机只和 8189、8190 通信。ComfyUI 只监听本机，由 `mobile_api.py` 通过 `http://127.0.0.1:8188` 和 WebSocket 转发。

```
iPhone App ──(Tailscale / 局域网)──► 8190 启动器  ──Popen──► start_mac.sh       → ComfyUI :8188 (仅本机)
                                 └──► 8189 mobile_api ──HTTP/WS──► 127.0.0.1:8188
```

## 2. 「一键起服务」一次完整流程

1. App 设备设置里填的地址是 `http://<电脑IP>:8189`。`APIClient.launcherURL` 把末尾端口去掉、换成 `:8190`，所以 **8190 是写死的**，Windows 上启动器也必须用 8190。
2. App 先 `GET :8190/status`，启动器对 8188、8189 各做一次 `socket.create_connection(("127.0.0.1", port))`，返回 `{"comfyui": true/false, "mobile_api": true/false}`，App 据此显示两个状态点。
3. 点「一键起服务」→ `POST :8190/start`。启动器对每个服务：端口已通就返回 `already_running`；不通就 `subprocess.Popen(["/bin/zsh", 脚本])` 起进程，stdout/stderr 写进 `logs/comfyui.log`、`logs/mobile_api.log`，并用 `start_new_session=True` 让子进程脱离启动器，启动器重启也不会带走它们。
4. App 每 5 秒查一次 `/status`，最多 6 次（约 30 秒），两个都为 true 就停。模型加载慢时 30 秒内可能还没好，之后手动刷新即可。

启动器能「随叫随到」靠的是 launchd 这层：

- plist 里 `RunAtLoad=true`：用户登录就启动；
- `KeepAlive=true`：进程退出就自动重启；
- 启动器只用 Python 标准库，不碰 GPU，所以基本不会崩。

前提是电脑开机、没睡眠、已登录（LaunchAgent 是用户级的）、Tailscale 在线。

## 3. Mac 能跑、Windows 起不来的原因（按可能性排）

### 3.1 启动器里写死了 macOS 的东西（最可能）

`qwen_launcher.py` 原样拷到 Windows 会出这些问题：

| 代码 | Windows 上的结果 |
|---|---|
| `["/bin/zsh", str(info["script"])]` | 没有 `/bin/zsh`，`Popen` 抛 `FileNotFoundError`。请求处理函数里没 try，连接直接断，手机端显示「启动指令发不出去」 |
| 脚本是 `start_mac.sh`、`start_mobile_api.sh` | Windows 不能直接执行 `.sh` |
| 脚本里 `./venv/bin/python` | Windows 的 venv 路径是 `venv\Scripts\python.exe` |
| `start_new_session=True` | Windows 上会被忽略，脱离父进程要用 `creationflags` |
| `open(info["log"], "a")` 不指定编码 | Windows 默认 GBK，ComfyUI 日志里有特殊字符时可能报 `UnicodeEncodeError` 退出 |

`/status` 用的 socket 检测是跨平台的，所以会出现「状态能查到（都是红点），但一点启动就失败」的现象。如果你看到的就是这样，基本就是这一条。

### 3.2 没有 launchd，启动器本身没常驻

Windows 没有 LaunchAgent。如果是手动开窗口跑的启动器，关掉窗口、注销、重启后 8190 就没了，`/status` 也会超时。需要用「任务计划程序」或 NSSM 代替（见 4.3）。

### 3.3 Windows 防火墙挡了 8189/8190

- 网络类型是「公用」时，入站默认全挡。
- 第一次运行 `python.exe` 监听端口时会弹「允许访问」框；如果是计划任务在后台启动，弹框看不到，等于默认拒绝。
- Tailscale 的虚拟网卡也受防火墙管。

表现：电脑本机 `curl http://127.0.0.1:8190/status` 正常，手机访问超时。

### 3.4 笔记本睡眠或电源策略

- 合盖/睡眠后，Tailscale 和所有服务都不可达，远程无法唤醒。
- 任务计划程序默认勾了「只有在计算机使用交流电源时才启动此任务」和「如果计算机改用电池电源，则停止」，拔电源时启动器会被停掉。

### 3.5 Tailscale 只在登录后运行

Windows 版 Tailscale 默认要用户登录后才连。重启后停在登录界面时，手机连不上。可以在 Tailscale 托盘菜单里打开 **Run unattended**。

## 4. Windows 移植步骤

以下假设 ComfyUI 目录是 `C:\ComfyUI`，venv 在 `C:\ComfyUI\venv`，按实际路径改。

### 4.1 两个 bat 启动脚本（替代 .sh）

`C:\ComfyUI\start_win.bat`：

```bat
@echo off
cd /d "%~dp0"
set PYTHONUTF8=1
rem 4070 8GB 显存，保留 --lowvram；Mac 专用的 MPS 环境变量不要带过来
venv\Scripts\python.exe main.py --listen 127.0.0.1 --port 8188 --lowvram %*
```

`C:\ComfyUI\start_mobile_api_win.bat`：

```bat
@echo off
cd /d "%~dp0"
set PYTHONUTF8=1
venv\Scripts\python.exe -m uvicorn mobile_api:app --host 0.0.0.0 --port 8189
```

先在 cmd 里各手动跑一次，确认 ComfyUI 能出图、`http://127.0.0.1:8189` 能打开，再接启动器。这样能把「服务本身起不来」（CUDA、依赖、模型路径问题）和「启动器拉不起来」分开排查。

### 4.2 启动器改成跨平台

只改 `SERVICES` 和 `start_service`，其余不动：

```python
import os
import sys

IS_WIN = os.name == "nt"

SERVICES = {
    "comfyui": {
        "port": 8188,
        "script": ROOT / ("start_win.bat" if IS_WIN else "start_mac.sh"),
        "log": LOG_DIR / "comfyui.log",
    },
    "mobile_api": {
        "port": 8189,
        "script": ROOT / ("start_mobile_api_win.bat" if IS_WIN else "start_mobile_api.sh"),
        "log": LOG_DIR / "mobile_api.log",
    },
}


def start_service(name: str, info: dict) -> str:
    if port_open(info["port"]):
        return "already_running"
    log_fh = open(info["log"], "a", encoding="utf-8", errors="replace")
    if IS_WIN:
        cmd = ["cmd.exe", "/c", str(info["script"])]
        # 不用 DETACHED_PROCESS：没有控制台时，bat 里的 python 会自己弹出新窗口
        kwargs = {
            "creationflags": subprocess.CREATE_NEW_PROCESS_GROUP
            | subprocess.CREATE_NO_WINDOW,
        }
    else:
        cmd = ["/bin/zsh", str(info["script"])]
        kwargs = {"start_new_session": True}
    try:
        subprocess.Popen(cmd, cwd=ROOT, stdout=log_fh, stderr=log_fh,
                         stdin=subprocess.DEVNULL, **kwargs)
    except OSError as e:
        return f"error: {e}"
    return "starting"
```

加了 `try`，启动失败时手机能收到 `error: ...` 而不是连接被断开。

### 4.3 让启动器常驻（替代 launchd）

推荐用任务计划程序（不需要装额外软件）：

1. 打开「任务计划程序」→「创建任务」（不是「创建基本任务」）。
2. **常规**：名称 `qwen-launcher`；选「只在用户登录时运行」（和 Mac 的 LaunchAgent 一致，也最容易排错）；勾「使用最高权限运行」。
3. **触发器**：新建 →「登录时」→ 你的账号。
4. **操作**：启动程序
   - 程序：`C:\ComfyUI\venv\Scripts\pythonw.exe`（`pythonw` 不弹黑窗）
   - 参数：`C:\ComfyUI\qwen_launcher.py`
   - 起始于：`C:\ComfyUI`
5. **条件**：取消「只有在计算机使用交流电源时才启动」和「如果计算机改用电池电源，则停止」。
6. **设置**：勾「如果任务失败，按以下频率重新启动」→ 1 分钟、重试 999 次（相当于 `KeepAlive`）；取消「如果任务运行时间超过以下时间，停止任务」。

用 `pythonw.exe` 时 print 没有输出位置，排错期间可以先用 `python.exe` 跑，确认没问题再换。

另一个选择是 NSSM 把它装成 Windows 服务，开机即启动、不需要登录；代价是服务跑在 session 0，日志和环境变量要单独配，排错更麻烦。

### 4.4 防火墙放行 8189、8190

管理员 PowerShell：

```powershell
New-NetFirewallRule -DisplayName "Qwen launcher 8190" -Direction Inbound -Protocol TCP -LocalPort 8190 -Action Allow
New-NetFirewallRule -DisplayName "Qwen mobile_api 8189" -Direction Inbound -Protocol TCP -LocalPort 8189 -Action Allow
```

8188 不要放行，它只给本机用。

### 4.5 电源与 Tailscale

- 设置 → 系统 → 电源：插电时「从不睡眠」；控制面板电源选项里「合上盖子时」插电设为「不采取任何操作」。
- Tailscale 托盘 → 勾 **Run unattended**。
- 手机 App 里新增设备，地址填 `http://<Windows 的 Tailscale IP>:8189`，用 `tailscale ip -4` 查。

## 5. 排查顺序

每一步通了再做下一步：

1. **服务本身**：cmd 手动跑两个 bat，本机浏览器打开 `http://127.0.0.1:8189`。不通就看 cmd 里的报错（CUDA、依赖、模型路径）。
2. **启动器本机**：cmd 里 `venv\Scripts\python.exe qwen_launcher.py`，另开窗口：
   ```bat
   curl http://127.0.0.1:8190/status
   curl -X POST http://127.0.0.1:8190/start
   ```
   `/start` 返回 `error: ...` 或连接断开，看 4.2；返回 `starting` 但端口一直不通，看 `logs\comfyui.log`、`logs\mobile_api.log`。
3. **跨机器**：Mac 上 `curl http://<Windows Tailscale IP>:8190/status`。本机通、远程不通就是防火墙（4.4）或 Tailscale（4.5）。
4. **常驻**：注销再登录，不手动开任何窗口，重复第 3 步。不通就看任务计划程序里该任务的「上次运行结果」和「历史记录」。
5. **手机**：App 里刷新状态 → 一键起服务 → 等两个绿点。

## 6. 安全提醒

启动器和 mobile_api 都没有鉴权，谁能连到 8189/8190 就能起服务、提交生图任务。只通过 Tailscale 或家里局域网用就行，不要在路由器上做端口映射暴露到公网。
