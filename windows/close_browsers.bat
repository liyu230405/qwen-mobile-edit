@echo off
REM 跑图前先把 Chrome/Edge 关掉,给它们腾内存。
REM 先礅好地关闭(给机会保存未存的内容),等几秒再检查有没有关干净,
REM 还在跑才强杀,不是一上来就暴力 kill。

echo 正在关闭 Chrome / Edge ...

taskkill /im chrome.exe >nul 2>&1
taskkill /im msedge.exe >nul 2>&1

timeout /t 5 /nobreak >nul

tasklist /fi "imagename eq chrome.exe" 2>nul | find /i "chrome.exe" >nul
if %errorlevel%==0 (
    echo Chrome 没有正常退出,强制关闭...
    taskkill /f /im chrome.exe >nul 2>&1
)

tasklist /fi "imagename eq msedge.exe" 2>nul | find /i "msedge.exe" >nul
if %errorlevel%==0 (
    echo Edge 没有正常退出,强制关闭...
    taskkill /f /im msedge.exe >nul 2>&1
)

echo 完成。
