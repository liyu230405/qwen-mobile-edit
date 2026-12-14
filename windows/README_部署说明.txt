手机图像编辑服务 + 远程启动器 - Windows 部署说明(游戏本)
================================================================

前提:已经按《Qwen-Image-2.1-Windows部署.md》把 ComfyUI 和模型部署好,
start_qwen.bat 能正常启动 ComfyUI(默认 127.0.0.1:8188)。

一、放文件
----------
把本目录(windows/)和上级 server/ 里的以下内容,复制到
ComfyUI_windows_portable\ComfyUI\ 目录下(和 main.py 同级;注意 start_qwen.bat
本身不在这里,它留在上一级 ComfyUI_windows_portable\ 根目录,和 python_embeded\ 同级,
不要移动它):

  ../server/mobile_api.py                         -> ComfyUI\mobile_api.py
  ../server/mobile_static\                         -> ComfyUI\mobile_static\
  qwen_launcher.py                                 -> ComfyUI\qwen_launcher.py
  close_browsers.bat                               -> ComfyUI\close_browsers.bat
  start_mobile_api.bat                             -> ComfyUI\start_mobile_api.bat
  start_launcher.bat                               -> ComfyUI\start_launcher.bat
  register_launcher.bat                            -> ComfyUI\register_launcher.bat
  QwenImageLauncher.xml                            -> ComfyUI\QwenImageLauncher.xml

  (新版 mobile_api.py 在代码里直接拼工作流,不需要单独的 workflow json 文件)

二、手动试跑一遍(确认能用)
--------------------------
1. 双击 start_qwen.bat,等 ComfyUI 完全启动("To see the GUI go to" 那一行)
2. 保持窗口开着,再双击 start_mobile_api.bat
   第一次运行会自动装 fastapi/uvicorn/python-multipart/aiohttp,等几秒装完
3. 看到 "Uvicorn running on http://0.0.0.0:8189" 就是转发服务启动成功
4. 手机浏览器打开 http://<这台电脑的局域网IP>:8189 确认能看到页面、能生成图片

三、注册远程启动器(让手机能"一键起服务")
------------------------------------------
目的:手机 App 里加这台电脑作为"设备"之后,不用跑去游戏本前面手动开窗口,
在手机上点"一键起服务"就能把 ComfyUI 和转发服务拉起来。

启动器本身(qwen_launcher.py)只做一件事:监听 8190 端口,查 8188/8189
端口在不在,不在就用 start_qwen.bat / start_mobile_api.bat 拉起来。
它不加载模型,几乎不会崩,所以要让它"开机/登录自动启动、崩了自动重启"。

1. 右键 register_launcher.bat,选"以管理员身份运行"
   (必须用管理员权限,否则任务计划注册不了"开机自启")
2. 看到"注册成功"就行了,它会立即跑一次,终端应该不会报红色的 ERROR
3. 验证:浏览器或手机浏览器打开 http://<局域网IP>:8190/status
   应该能看到类似 {"comfyui": false, "mobile_api": false} 这样的 JSON
   (true/false 取决于这两个服务当时在不在跑)
4. 以后重启电脑、重新登录 Windows,这个启动器都会自动在后台跑起来,
   不需要再手动双击任何 bat

四、手机 App 里添加这台设备
----------------------------
打开手机 App -> 右上角齿轮(设置) -> 添加设备:
  名称: 随便填,比如"游戏本"
  地址: http://<这台电脑的局域网IP(或 Tailscale IP)>:8189

添加后切到这台设备,进编辑页点"查看状态"确认连得上,连不上点"一键起服务"。

五、常见问题
------------
- register_launcher.bat 报"注册失败": 没有用管理员权限运行,右键选"以管理员身份运行"
- /status 查不到或连不上: 先确认 register_launcher.bat 执行成功、Windows
  防火墙没有拦截 8188/8189/8190 这三个端口的局域网入站连接
  (第一次有程序监听新端口时,Windows 通常会弹出"允许访问"的提示,点允许即可;
   如果错过了那次提示,去"Windows Defender 防火墙" -> "允许的应用"里手动勾选)
- "一键起服务"点了但 ComfyUI 一直起不来: 看 ComfyUI\logs\comfyui.log,
  通常是显存不够、模型文件路径不对,参照《Qwen-Image-2.1-Windows部署.md》第 8 节排查
- 想取消开机自启: 用管理员权限打开 cmd,运行
    schtasks /delete /tn "QwenImageLauncher" /f
- 这个服务没做密码校验,谁知道这个地址都能用。只在信任的网络/Tailscale 范围内用,
  不要把 8188/8189/8190 这几个端口暴露到公网

六、这份包和之前的区别
----------------------
本仓库的 server/mobile_api.py 是带会话、设备管理、局部重绘的新接口(/api/generate),
手机 App 只配这一版。

七、跑图前自动关浏览器(可选,给 8GB 显存腾内存)
------------------------------------------------
close_browsers.bat 会先正常关闭 Chrome 和 Edge(给机会保存未存的内容),
等 5 秒后还没退出才强杀。单独用:双击它即可。

想让它每次跑图自动执行,把游戏本上 start_qwen.bat 改成:

  @echo off
  cd /d "%~dp0"
  call ComfyUI\close_browsers.bat
  .\python_embeded\python.exe -s ComfyUI\main.py --windows-standalone-build --listen 127.0.0.1 --port 8188 --lowvram
  pause

配合 --lowvram,8GB 显存 + 16GB 内存的配置能稳定连跑 10+ 张图不崩。
