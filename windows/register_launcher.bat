@echo off
REM 以管理员身份运行此脚本,将 qwen_launcher 注册为任务计划:
REM 开机/登录自动启动,崩溃后 1 分钟内自动重启(最多重试 999 次)。
REM 重复运行此脚本是安全的,会覆盖之前的注册。

set "PKG_DIR=%~dp0"
set "COMFYUI_DIR=%PKG_DIR%.."
for %%i in ("%COMFYUI_DIR%") do set "COMFYUI_DIR=%%~fi"
set "PYTHON=%COMFYUI_DIR%\..\python_embeded\python.exe"
for %%i in ("%PYTHON%") do set "PYTHON=%%~fi"
set "SCRIPT=%COMFYUI_DIR%\qwen_launcher.py"
set "XML_TEMPLATE=%PKG_DIR%QwenImageLauncher.xml"
set "XML_OUT=%TEMP%\QwenImageLauncher_generated.xml"

if not exist "%PYTHON%" (
    echo 找不到 %PYTHON%
    echo 请确认本包已放在 ComfyUI_windows_portable\ComfyUI\ 目录下。
    pause
    exit /b 1
)

echo 生成任务计划 XML:
echo   Python  : %PYTHON%
echo   脚本    : %SCRIPT%
echo   工作目录: %COMFYUI_DIR%
echo.

powershell -NoProfile -Command ^
    "(Get-Content -Raw -Encoding UTF8 '%XML_TEMPLATE%')" ^
    " -replace '__PYTHON_PATH__', '%PYTHON%'" ^
    " -replace '__SCRIPT_PATH__', '%SCRIPT%'" ^
    " -replace '__WORKDIR_PATH__', '%COMFYUI_DIR%'" ^
    " | Set-Content -Encoding Unicode '%XML_OUT%'"

schtasks /delete /tn "QwenImageLauncher" /f 2>nul
schtasks /create /tn "QwenImageLauncher" /xml "%XML_OUT%" /f

if %errorlevel% == 0 (
    echo 注册成功。下次登录/重启后会自动启动,崩溃后也会自动重启。
    schtasks /run /tn "QwenImageLauncher"
    echo 已触发立即运行一次。
) else (
    echo 注册失败,请右键以"管理员身份运行"此脚本。
)

echo.
pause
