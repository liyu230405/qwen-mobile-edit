@echo off
REM 启动器本体,只用标准库,不需要额外装依赖。
REM 任务计划程序会在开机/登录时调用这个 bat,不需要手动双击。
cd /d "%~dp0"
..\python_embeded\python.exe -s qwen_launcher.py
