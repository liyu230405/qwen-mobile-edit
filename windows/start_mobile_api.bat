@echo off
REM 把本文件、mobile_api.py、mobile_static、qwen_launcher.py、
REM user\default\workflows\qwen21_edit_api.json 一起放到
REM ComfyUI_windows_portable\ComfyUI\ 目录下(和 main.py 同级), 然后双击运行。
REM 需要先启动 start_qwen.bat(ComfyUI 本体), 保持它的窗口开着。
cd /d "%~dp0"
..\python_embeded\python.exe -s -m pip install fastapi uvicorn python-multipart aiohttp --quiet
..\python_embeded\python.exe -s -m uvicorn mobile_api:app --host 0.0.0.0 --port 8189
pause
