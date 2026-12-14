# Qwen Mobile Edit

用 iPhone 远程控制一台电脑上的 [ComfyUI](https://github.com/comfyanonymous/ComfyUI)，跑 [Qwen-Image 2.1](https://github.com/QwenLM/Qwen-Image) 做图像生成和编辑。

```
iPhone App ──HTTP(局域网 / Tailscale)──▶ 电脑上的 mobile_api(:8189) ──▶ 本机 ComfyUI(:8188)
                └──一键起服务──▶ 启动器(:8190) ──拉起──▶ ComfyUI 和 mobile_api
```

手机只跟 8189、8190 通信。ComfyUI 只监听 `127.0.0.1`，不直接暴露。

## 能做什么

- 对话式多轮生图：每轮在上一轮结果上继续改，会话保存在电脑上。
- 参考图最多 6 张，提示词里写「图N」会自动跟着增删改号。
- 卡片库：角色卡、服装卡、姿势卡，提示词里写 `@名字` 展开成参考图或文字。
- 局部重绘：在结果图上涂抹，只重画涂抹区域，其余贴回原图。
- 「更弱一点 / 更强一点」：降低重绘强度或拿结果当底图再跑同一条指令。
- 多台电脑：设置里保存多台设备（Mac、Windows 游戏本），随时切换。
- 分享扩展：相册、微信等「分享 → Qwen 编辑」，直接提交或先存进 App 再改。
- 完成提醒：编辑结束时发本地通知；App 被强杀后由服务端推 Bark 或 ntfy。

## 目录

| 路径 | 内容 |
|---|---|
| `ios/` | iOS App（SwiftUI，含主 App、分享扩展、UI 测试），XcodeGen 工程 |
| `server/mobile_api.py` | 转发服务：上传图片、提交任务、查进度、会话、局部重绘、推送 |
| `server/mobile_static/` | 手机浏览器直接访问 `:8189` 时的网页版界面 |
| `server/qwen_launcher.py`、`start_mac.sh`、`start_mobile_api.sh` | Mac 版启动器：开机常驻，按手机请求拉起服务 |
| `server/tests/fake_backend.py` | 假 ComfyUI，给 UI 测试用，不加载模型 |
| `windows/` | Windows 版启动器和任务计划注册脚本 |
| `docs/remote-launch.md` | 远程起服务的原理说明 |

## 准备模型

本仓库不含模型和 ComfyUI 本体。需要先装好 ComfyUI，并装上自定义节点
[ComfyUI-GGUF](https://github.com/city96/ComfyUI-GGUF)，然后把下面三个文件放进
ComfyUI 的 `models/` 对应目录（文件名写在 `server/mobile_api.py` 顶部，可以改）：

| 常量 | 默认文件名 | 放到 |
|---|---|---|
| `UNET` | `qwen-image-2.1-UC-Q4_K_M.gguf` | `models/unet` |
| `CLIP` | `qwen3vl_8b_heretic-Q4_K_M.gguf` | `models/text_encoders` |
| `VAE` | `qwen_image_2.1_vae_bf16.safetensors` | `models/vae` |

量化档位按显存选，8GB 显存建议用 Q4 并加 `--lowvram`。

## 在 Mac 上跑

1. 把 `server/` 里的 `mobile_api.py`、`mobile_static/`、`qwen_launcher.py`、
   `start_mac.sh`、`start_mobile_api.sh` 复制到 ComfyUI 目录（和 `main.py` 同级）。
2. 在 ComfyUI 的虚拟环境里装依赖：

   ```
   ./venv/bin/pip install fastapi "uvicorn[standard]" python-multipart aiohttp
   ```

3. 先启动 ComfyUI（`start_mac.sh` 按 16GB Apple Silicon 写的，其他机器按需改参数），
   再启动转发服务：

   ```
   ./venv/bin/python -m uvicorn mobile_api:app --host 0.0.0.0 --port 8189
   ```

4. 想要「一键起服务」，用 launchd 常驻 `qwen_launcher.py`（只监听 8190，不加载模型）。

## 在 Windows 上跑

见 `windows/README_部署说明.txt`：把 `server/mobile_api.py`、`server/mobile_static/`
和 `windows/` 里的脚本放进便携版 ComfyUI，管理员运行 `register_launcher.bat`
注册开机自启。

## 装 App

```
cd ios && xcodegen generate && open QwenMobileEdit.xcodeproj
```

Xcode → Signing & Capabilities → Team 选自己的 Apple ID。免费账号签名 7 天过期，
到期连上 Mac 重新运行一次即可，App 里的设置会保留。

首次打开进设置，添加设备：名称随便填，地址填 `http://<电脑IP>:8189`。
电脑和手机要在同一局域网，或都登录同一个 Tailscale 账号。

分享扩展和主 App 通过 App Group 共享设备列表和卡片库，两边的 Bundle ID 前缀
在 `ios/project.yml` 里，改一处即可。

## 完成推送（可选）

免费 Apple 账号没有 APNs。想在 App 被强杀后仍能收到提醒，在
`mobile_data/notify.json` 写一份配置（文件不存在就不推）：

```json
{"type": "bark", "url": "https://api.day.app/<你的key>"}
```

或 `{"type": "ntfy", "url": "https://ntfy.sh/<你的topic>"}`。

## 测试

`server/tests/fake_backend.py` 复用真实的 `mobile_api` 路由，只把 ComfyUI 换成假的，
提交后约 2 秒返回一张纯色图，所有提交过的工作流写到 `/tmp/fake_prompts.jsonl`：

```
python server/tests/fake_backend.py
```

`ios/QwenMobileEditUITests` 是 XCUITest，覆盖生图、多轮编辑、局部重绘、卡片库等流程，
需要模拟器上的 App 连到这个假后端。

## 安全

这个服务没有密码。谁能访问这个地址就能用它生图、读会话。只在自己的局域网或
Tailscale 里用，不要把 8188、8189、8190 暴露到公网。

## 许可

MIT，见 `LICENSE`。Qwen-Image 模型、ComfyUI 及其自定义节点各自遵循上游许可。
