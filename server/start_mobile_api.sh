#!/bin/zsh
# 启动手机图像编辑 API 服务(需要 ComfyUI 已经在跑, start_mac.sh)
cd "$(dirname "$0")"
./venv/bin/python -m uvicorn mobile_api:app --host 0.0.0.0 --port 8189
