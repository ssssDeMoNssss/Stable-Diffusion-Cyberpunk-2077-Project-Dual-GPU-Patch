#!/bin/bash
set -uo pipefail

SD_DIR="/home/shokveiv/stable-diffusion-webui"
BACKUP_DIR="$SD_DIR/backups_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BACKUP_DIR"

echo ">>> Бэкап текущего состояния"
sudo cp /etc/systemd/system/stable-diffusion-gpu0.service "$BACKUP_DIR/" 2>/dev/null
sudo cp /etc/systemd/system/stable-diffusion-gpu1.service "$BACKUP_DIR/" 2>/dev/null
sudo cp /etc/systemd/system/gpu-picker.service "$BACKUP_DIR/" 2>/dev/null
cp "$SD_DIR/ui-config.json" "$BACKUP_DIR/" 2>/dev/null
cp "$SD_DIR/styles.csv" "$BACKUP_DIR/" 2>/dev/null

sudo systemctl stop stable-diffusion-gpu0 stable-diffusion-gpu1 gpu-picker 2>/dev/null

echo ">>> Power limit + persistence mode"
sudo nvidia-smi -pm 1
sudo nvidia-smi -i 0 -pl 260
sudo nvidia-smi -i 1 -pl 280

echo ">>> systemd unit GPU0 (display card)"
sudo tee /etc/systemd/system/stable-diffusion-gpu0.service > /dev/null << 'UNIT0'
[Unit]
Description=Stable Diffusion WebUI - GPU 0 (display card)
After=network.target

[Service]
Type=simple
User=shokveiv
WorkingDirectory=/home/shokveiv/stable-diffusion-webui
Environment="CUDA_VISIBLE_DEVICES=0"
Environment="CUDA_MODULE_LOADING=LAZY"
Environment="PYTORCH_CUDA_ALLOC_CONF=garbage_collection_threshold:0.9,max_split_size_mb:512"
Environment="SAFETENSORS_FAST_GPU=1"
Environment="COMMANDLINE_ARGS=--listen --xformers --no-half-vae --port 7861 --api --enable-insecure-extension-access --api-log --skip-torch-cuda-test"
ExecStart=/home/shokveiv/stable-diffusion-webui/webui.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT0

echo ">>> systemd unit GPU1 (compute)"
sudo tee /etc/systemd/system/stable-diffusion-gpu1.service > /dev/null << 'UNIT1'
[Unit]
Description=Stable Diffusion WebUI - GPU 1 (compute)
After=network.target

[Service]
Type=simple
User=shokveiv
WorkingDirectory=/home/shokveiv/stable-diffusion-webui
Environment="CUDA_VISIBLE_DEVICES=1"
Environment="CUDA_MODULE_LOADING=LAZY"
Environment="PYTORCH_CUDA_ALLOC_CONF=garbage_collection_threshold:0.9,max_split_size_mb:512"
Environment="SAFETENSORS_FAST_GPU=1"
Environment="COMMANDLINE_ARGS=--listen --xformers --no-half-vae --port 7860 --api --enable-insecure-extension-access --api-log --skip-torch-cuda-test"
ExecStart=/home/shokveiv/stable-diffusion-webui/webui.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT1

echo ">>> GPU picker (веб-переключатель на 8080)"
sudo mkdir -p /opt/gpu-picker
sudo tee /opt/gpu-picker/gpu_picker.py > /dev/null << 'PICKER'
import subprocess
from http.server import BaseHTTPRequestHandler, HTTPServer

def gpu_stats():
    out = subprocess.run(
        ["nvidia-smi", "--query-gpu=index,name,utilization.gpu,memory.used,memory.total,power.draw",
         "--format=csv,noheader,nounits"],
        capture_output=True, text=True
    ).stdout.strip().splitlines()
    stats = {}
    for line in out:
        idx, name, util, mem_used, mem_total, power = [x.strip() for x in line.split(",")]
        stats[idx] = dict(name=name, util=util, mem_used=mem_used, mem_total=mem_total, power=power)
    return stats

HOST_IP = "192.168.1.136"

CARD = """
<div class="card">
  <h2>GPU {idx} — {name}</h2>
  <p>Загрузка: {util}% | VRAM: {mem_used} / {mem_total} MB | Питание: {power} W</p>
  <a class="btn" href="http://{host}:{port}" target="_blank">Открыть WebUI (порт {port})</a>
</div>
"""

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        stats = gpu_stats()
        cards = ""
        cards += CARD.format(idx="0", host=HOST_IP, port=7861, **stats.get("0", dict(name="n/a", util="-", mem_used="-", mem_total="-", power="-")))
        cards += CARD.format(idx="1", host=HOST_IP, port=7860, **stats.get("1", dict(name="n/a", util="-", mem_used="-", mem_total="-", power="-")))
        html = f"""<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="5">
<title>GPU Picker</title>
<style>
body {{ font-family: sans-serif; background:#111; color:#eee; padding:40px; }}
.card {{ background:#222; border-radius:10px; padding:20px; margin-bottom:20px; }}
.btn {{ display:inline-block; margin-top:10px; padding:10px 18px; background:#3a7; color:#fff; text-decoration:none; border-radius:6px; }}
</style></head>
<body>
<h1>Stable Diffusion — выбор GPU</h1>
{cards}
</body></html>"""
        self.send_response(200)
        self.send_header("Content-type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(html.encode("utf-8"))

    def log_message(self, format, *args):
        pass

if __name__ == "__main__":
    HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
PICKER

sudo tee /etc/systemd/system/gpu-picker.service > /dev/null << 'UNITP'
[Unit]
Description=GPU Picker for Stable Diffusion WebUI
After=network.target

[Service]
Type=simple
User=shokveiv
ExecStart=/usr/bin/python3 /opt/gpu-picker/gpu_picker.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNITP

echo ">>> xformers (без апгрейда torch, только VRAM-экономия на Pascal)"
TORCH_BEFORE=$("$SD_DIR/venv/bin/pip" show torch 2>/dev/null | grep Version)
"$SD_DIR/venv/bin/pip" install xformers --no-deps
TORCH_AFTER=$("$SD_DIR/venv/bin/pip" show torch 2>/dev/null | grep Version)
echo "torch до: $TORCH_BEFORE / после: $TORCH_AFTER (должны совпадать)"
"$SD_DIR/venv/bin/python" -c "import xformers; print('xformers OK', xformers.__version__)"

echo ">>> LCM-LoRA (SD1.5) — ускоряет генерацию до 4-8 шагов"
mkdir -p "$SD_DIR/models/Lora"
if [ ! -f "$SD_DIR/models/Lora/lcm-lora-sdv1-5.safetensors" ]; then
  wget -q --show-progress -O "$SD_DIR/models/Lora/lcm-lora-sdv1-5.safetensors" \
    "https://huggingface.co/latent-consistency/lcm-lora-sdv1-5/resolve/main/pytorch_lora_weights.safetensors"
else
  echo "LCM-LoRA уже скачана, пропускаю"
fi

echo ">>> Дефолты интерфейса (ui-config.json)"
python3 - << 'PYEOF'
import json

path = "/home/shokveiv/stable-diffusion-webui/ui-config.json"
try:
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    cfg = {}

positive = (
    "cyberpunk mercenary android, detailed metallic mask with glowing green neon eyes, "
    "hood over head, exposed wires and mechanical joints, circuit board pattern fabric details, "
    "armored metallic shoulder and arm plating, sleek black tactical streetwear, "
    "standing in a rainy neon-lit cyberpunk city alley, blurred neon signage bokeh background, "
    "wet reflective pavement, cinematic moody lighting, teal and magenta color palette, "
    "extremely detailed, intricate details, sharp focus, depth of field, photorealistic, "
    "8k uhd, masterpiece, best quality, dramatic atmosphere, cyberpunk 2077 aesthetic"
)
negative = (
    "blurry, low quality, worst quality, jpeg artifacts, deformed, disfigured, bad anatomy, "
    "bad proportions, extra limbs, extra fingers, mutated hands, missing arms, missing legs, "
    "floating limbs, disconnected limbs, malformed limbs, duplicate, cropped, out of frame, "
    "poorly drawn face, watermark, text, logo, oversaturated, cartoon, flat lighting"
)

cfg["txt2img/Sampling method/value"] = "Euler a"
cfg["txt2img/CFG Scale/value"] = 1.5
cfg["txt2img/Width/value"] = 528
cfg["txt2img/Height/value"] = 736
cfg["txt2img/Hires. fix/value"] = True
cfg["txt2img/Upscale by/value"] = 1.5
cfg["txt2img/Upscaler/value"] = "R-ESRGAN 4x+"
cfg["txt2img/Hires steps/value"] = 0
cfg["txt2img/Denoising strength/value"] = 0.5
cfg["txt2img/Prompt/value"] = positive
cfg["txt2img/Negative prompt/value"] = negative

bogus_key = "txt2img/Sampling steps/value"
if bogus_key in cfg:
    del cfg[bogus_key]

real_steps_key = None
for key in list(cfg.keys()):
    if key.lower().startswith("customscript/sampler.py/txt2img/") and "sampling steps" in key.lower():
        real_steps_key = key
        break
if real_steps_key is None:
    real_steps_key = "customscript/sampler.py/txt2img/Sampling steps/value"
cfg[real_steps_key] = 6

with open(path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=4, ensure_ascii=False)

print("ui-config.json обновлён, ключей всего:", len(cfg))
print("Sampling steps ключ:", real_steps_key, "=", cfg[real_steps_key])
PYEOF

echo ">>> Стиль LCM Turbo (единственный переключатель LoRA, без дублирования в промпте)"
STYLES_FILE="$SD_DIR/styles.csv"
if [ ! -f "$STYLES_FILE" ]; then
  echo "name,prompt,negative_prompt" > "$STYLES_FILE"
fi
if ! grep -q "^LCM Turbo," "$STYLES_FILE"; then
  echo "LCM Turbo,\"<lora:lcm-lora-sdv1-5:1>\",\"\"" >> "$STYLES_FILE"
fi

echo ">>> Автозапуск после перезагрузки сервера"
sudo systemctl daemon-reload
sudo systemctl enable stable-diffusion-gpu0 stable-diffusion-gpu1 gpu-picker
sudo systemctl restart stable-diffusion-gpu0 stable-diffusion-gpu1 gpu-picker

echo ">>> Ждём поднятия (45 сек)"
sleep 45

echo ">>> Проверка"
curl -s -o /dev/null -w "GPU0 (7861): %{http_code}\n" http://127.0.0.1:7861/sdapi/v1/options
curl -s -o /dev/null -w "GPU1 (7860): %{http_code}\n" http://127.0.0.1:7860/sdapi/v1/options
python3 -c "import json; json.load(open('$SD_DIR/ui-config.json')); print('ui-config.json валиден')"
systemctl is-enabled stable-diffusion-gpu0
systemctl is-enabled stable-diffusion-gpu1
systemctl is-enabled gpu-picker

echo "=================================================================="
echo "GPU 0 (desktop):  http://192.168.1.136:7861"
echo "GPU 1 (compute):  http://192.168.1.136:7860"
echo "Переключатель:    http://192.168.1.136:8080"
echo "Бэкап:            $BACKUP_DIR"
echo "=================================================================="
