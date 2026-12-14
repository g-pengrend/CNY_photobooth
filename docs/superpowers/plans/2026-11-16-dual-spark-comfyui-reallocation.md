# Dual-Spark ComfyUI Reallocation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Reallocate CNY photobooth's double ComfyUI workflows across two NVIDIA DGX Spark nodes by establishing ComfyUI Video on Spark 2 (`gx10-ce4a`) while keeping ComfyUI Image, Kiosk Frontend (port 5000), and Receiver (port 5001) on Spark 1 (`breadnbiscuit`).

**Architecture:** 
- Spark 1 (`breadnbiscuit`, `192.168.200.1`): Hosts Kiosk Frontend (`:5000`), Receiver Orchestrator (`:5001`), and ComfyUI Image Server (`:8188`).
- Spark 2 (`gx10-ce4a`, `192.168.200.2`): Dedicated ComfyUI Video Server (`:8189`) hosting Wan2.2 video pipeline.
- Interconnect: 200 Gbps direct connection (`192.168.200.x`) for sub-millisecond workflow dispatch and video streaming.

**Tech Stack:** PyTorch 2.11 + cu130 (ARM64 Grace Blackwell GB10), ComfyUI, Flask, rsync, SSH.

**Spec:** User request to sync only active pipeline models for image and video creation, offload video ComfyUI to Spark 2, and maintain Frontend on `breadnbiscuit:5000` and Receiver on `breadnbiscuit:5001`.

## Global Constraints
- Target platform: Ubuntu 24.04.5 LTS ARM64 (Grace Blackwell GB10) on both nodes.
- Direct high-speed network: `192.168.200.1` (Spark 1) and `192.168.200.2` (Spark 2).
- Only sync active pipeline models (~35 GB total): no unused checkpoints/loras/diffusion models.
- Preserve Kiosk frontend on `0.0.0.0:5000` and Receiver on `0.0.0.0:5001` on Spark 1.

## Review Focus
- Python environment portability: Verify `conda activate comfy_spark` resolves correctly on Spark 2.
- Model discovery: Verify ComfyUI on Spark 2 finds `wan2.2-rapid-mega-aio-v11.safetensors` and active models.
- Network routing: Verify Spark 1's receiver dispatches video workflows to `192.168.200.2:8189` and correctly proxies `/view` streaming.
- Firewall / listen address: Verify ComfyUI on Spark 2 binds to `0.0.0.0:8189` and responds to Spark 1 over `192.168.200.2`.
- GPU allocation: Verify MPS is no longer required on Spark 1 or Spark 2 for single-workflow dedicated execution.

---

### Task 1: Sync Conda Environment & Shell Initialization to Spark 2

**Files:**
- Create/Sync on Spark 2: `/home/ai-cc/miniconda3/`
- Modify on Spark 2: `~/.bashrc`

- [ ] **Step 1: Rsync miniconda3 across the 200 Gbps link to Spark 2**
  Run: `rsync -ah --info=progress2 /home/ai-cc/miniconda3/ ai-cc@192.168.200.2:/home/ai-cc/miniconda3/`
- [ ] **Step 2: Append conda initialization block to Spark 2's ~/.bashrc**
  Configure Spark 2's `~/.bashrc` with miniconda paths so interactive and non-interactive shells can access conda.
- [ ] **Step 3: Verify PyTorch and CUDA GB10 detection on Spark 2**
  Run via SSH: `/home/ai-cc/miniconda3/envs/comfy_spark/bin/python -c "import torch; assert torch.cuda.is_available(); print(torch.cuda.get_device_name(0))"`
  Ensure it reports `NVIDIA GB10`.

---

### Task 2: Sync ComfyUI Codebase, Custom Nodes, and Active Pipeline Models

**Files:**
- Sync on Spark 2: `/home/ai-cc/Documents/projects/ComfyUI/`
- Target Model Paths on Spark 2:
  - `models/checkpoints/wan2.2-rapid-mega-aio-v11.safetensors`
  - `models/diffusion_models/zImageTurboFP8Kijai_fp8ScaledE4m3fn.safetensors`
  - `models/text_encoders/qwen3_4b_fp8_scaled.safetensors`
  - `models/insightface/`
  - `models/facedetection/`
  - `models/facerestore_models/codeformer-v0.1.0.pth`
  - `models/vae/ae.safetensors`
  - `models/loras/hari_raya_jawi_text_000004750.safetensors`

- [ ] **Step 1: Sync ComfyUI source code and custom nodes (excluding models & output)**
  Run: `rsync -ah --info=progress2 --exclude 'models' --exclude 'output' --exclude '.git' /home/ai-cc/Documents/projects/ComfyUI/ ai-cc@192.168.200.2:/home/ai-cc/Documents/projects/ComfyUI/`
- [ ] **Step 2: Create model directory structure on Spark 2**
  Run via SSH on Spark 2: `mkdir -p /home/ai-cc/Documents/projects/ComfyUI/models/{checkpoints,diffusion_models,text_encoders,insightface,facedetection,facerestore_models,vae,loras}`
- [ ] **Step 3: Sync only the active pipeline models over the 200 Gbps interconnect**
  Sync the specific files:
  - Wan2.2 video checkpoint (`wan2.2-rapid-mega-aio-v11.safetensors`)
  - Image diffusion model (`zImageTurboFP8Kijai_fp8ScaledE4m3fn.safetensors`)
  - Text encoder (`qwen3_4b_fp8_scaled.safetensors`)
  - VAE (`ae.safetensors`)
  - InsightFace (`inswapper_128.onnx` and `buffalo_l/`)
  - Face restore (`codeformer-v0.1.0.pth`)
  - Face detection (`parsing_parsenet.pth`, `yolov5l-face.pth`)
  - LoRA (`hari_raya_jawi_text_000004750.safetensors`)
- [ ] **Step 4: Verify models on Spark 2**
  Check that all synced models exist and verify checksums/sizes match Spark 1.

---

### Task 3: Configure Network Routing & Dual-Spark Service Launchers

**Files:**
- Create on Spark 2: `/home/ai-cc/Documents/projects/ComfyUI/start_video_server.sh`
- Modify on Spark 1: `/home/ai-cc/Documents/projects/CNY_photobooth/dgx_photobooth/config.py`
- Create on Spark 1: `/home/ai-cc/Documents/projects/CNY_photobooth/deploy/linux_mac/2_dual_spark_cluster.sh`

- [ ] **Step 1: Create ComfyUI Video server launcher on Spark 2**
  Create executable script `start_video_server.sh` on Spark 2:
  Launches `python main.py --cuda-malloc --gpu-only --port 8189 --listen 0.0.0.0` inside a tmux session `comfy_video`.
- [ ] **Step 2: Update receiver config on Spark 1 to route video jobs to Spark 2**
  In `/home/ai-cc/Documents/projects/CNY_photobooth/dgx_photobooth/config.py`, support `COMFY_VIDEO_HOST` or auto-detect `192.168.200.2` so that video jobs dispatch to `http://192.168.200.2:8189`.
- [ ] **Step 3: Create cluster orchestrator script on Spark 1 (`2_dual_spark_cluster.sh`)**
  A script that:
  - Verifies Spark 2 is reachable at `192.168.200.2`.
  - Ensures ComfyUI Video is running on Spark 2 (starts it over SSH if not already running).
  - Starts ComfyUI Image (`:8188`), Receiver (`:5001`), and Frontend (`:5000`) on Spark 1.
- [ ] **Step 4: Update receiver to disable MPS requirement when running distributed**
  Image generation on Spark 1 and video generation on Spark 2 can now each utilize 100% of their respective GB10 GPU without MPS priorities.

---

### Task 4: End-to-End Verification

- [ ] **Step 1: Start ComfyUI Video on Spark 2 and verify HTTP API**
  Start `comfy_video` on Spark 2.
  From Spark 1, curl `http://192.168.200.2:8189/system_stats` and verify HTTP 200 with GPU utilization and model availability.
- [ ] **Step 2: Start ComfyUI Image on Spark 1 and verify HTTP API**
  Start ComfyUI on Spark 1 on port 8188.
  Curl `http://127.0.0.1:8188/system_stats` and verify HTTP 200.
- [ ] **Step 3: Start Receiver (5001) and Frontend (5000) on Spark 1**
  Verify frontend loads at `http://127.0.0.1:5000` (or `breadnbiscuit:5000`).
  Verify receiver `/api/jobs` and `/health` respond at `http://127.0.0.1:5001`.
- [ ] **Step 4: Verify cross-node video routing**
  Trigger workflow or verify workflow payload generation to ensure prompt targets `192.168.200.2:8189`.
