#!/bin/zsh
# Launch ComfyUI for Qwen-Image 2.1 (GGUF) on a 16GB Apple Silicon Mac.
cd "$(dirname "$0")"

# Let MPS use unified memory freely instead of failing at the default high-watermark
export PYTORCH_MPS_HIGH_WATERMARK_RATIO=0.0
export PYTORCH_ENABLE_MPS_FALLBACK=1

# --lowvram: unload the text encoder after use so the DiT fits in memory
# --listen 127.0.0.1: only reachable from this machine
./venv/bin/python main.py --listen 127.0.0.1 --port 8188 --lowvram --force-fp16 "$@"
