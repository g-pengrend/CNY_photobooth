#!/bin/bash
# ========================================================
# Dual-Spark Photobooth Cluster Launcher
# - Spark 1 (breadnbiscuit / 192.168.200.1): ComfyUI Image 8188 + Receiver 5001 + Frontend 5000 + Cloudflare
# - Spark 2 (gx10-ce4a     / 192.168.200.2): ComfyUI Video 8189 (via 200 Gbps direct link)
# ========================================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COMFY_DIR="${COMFY_DIR:-$HOME/Documents/projects/ComfyUI}"
CONDA_PROFILE="${CONDA_PROFILE:-$HOME/miniconda3/etc/profile.d/conda.sh}"
SPARK2_IP="${SPARK2_IP:-192.168.200.2}"
SPARK2_PORT=8189
CLOUDFLARE_URL="http://localhost:5001"
SESSION="photobooth"

cleanup() {
    echo ""
    echo "=========================================="
    echo "  CLEANING UP CLUSTER SERVICES"
    echo "=========================================="
    tmux kill-session -t $SESSION 2>/dev/null || true
    ssh -o ConnectTimeout=3 ai-cc@"$SPARK2_IP" "tmux kill-session -t comfy_video 2>/dev/null" || true
    echo "Done. All services stopped on Spark 1 and Spark 2."
}
trap cleanup INT TERM

echo "========================================================"
echo "  🚀 INITIALIZING DUAL-SPARK PHOTOBOOTH CLUSTER"
echo "========================================================"
echo "  • Spark 1 Host:        breadnbiscuit (192.168.200.1)"
echo "  • Spark 2 Video Host:  $SPARK2_IP"
echo "  • ComfyUI Image (S1):  Port 8188 (100% GPU 0 - No MPS)"
echo "  • ComfyUI Video (S2):  Port $SPARK2_PORT on Spark 2"
echo "  • Receiver API:        Port 5001"
echo "  • Frontend Web App:    Port 5000"
echo "========================================================"

# 1. Verify Spark 2 Reachability
echo -n "Checking Spark 2 connectivity over 200 Gbps link ($SPARK2_IP)... "
if ! ping -c 1 -W 2 "$SPARK2_IP" > /dev/null 2>&1; then
    echo "❌ FAILED"
    echo "Error: Cannot reach Spark 2 at $SPARK2_IP. Check 200G link interface."
    exit 1
fi
echo "✅ OK"

# 2. Ensure ComfyUI Video is active on Spark 2
echo "Ensuring ComfyUI Video Server is active on Spark 2..."
ssh -o ConnectTimeout=5 ai-cc@"$SPARK2_IP" "bash /home/ai-cc/Documents/projects/ComfyUI/start_video_server.sh --daemon"

# 3. Wait for Spark 2 Video Server to listen on port 8189
echo -n "Waiting for Spark 2 ComfyUI Video port $SPARK2_PORT... "
WAIT_COUNT=0
while [ $WAIT_COUNT -lt 15 ]; do
    if nc -z -w 1 "$SPARK2_IP" "$SPARK2_PORT" 2>/dev/null; then
        echo "✅ READY"
        break
    fi
    sleep 1
    ((WAIT_COUNT++))
done

if [ $WAIT_COUNT -ge 15 ]; then
    echo "⚠️ Warning: Spark 2 port $SPARK2_PORT not yet responding; continuing startup..."
fi

# 4. Clean up any leftover MPS on Spark 1 (Single image workload needs no MPS)
echo "Disabling MPS on Spark 1..."
echo quit | nvidia-cuda-mps-control 2>/dev/null || true
sudo pkill -9 nvidia-cuda-mps 2>/dev/null || true
sudo rm -rf /tmp/nvidia-mps /tmp/nvidia-log 2>/dev/null || true

# 5. Launch local services in tmux session on Spark 1
tmux kill-session -t $SESSION 2>/dev/null || true
tmux new-session -d -s $SESSION -n "Cluster"

# Pane 0: ComfyUI Image (Port 8188)
tmux select-pane -t $SESSION -T "ComfyUI Image (S1:8188)"
tmux send-keys -t $SESSION "[ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$COMFY_DIR' && python main.py --cuda-malloc --gpu-only --fp8_e4m3fn-unet --port 8188 --listen 0.0.0.0" C-m

# Pane 1: Spark 2 ComfyUI Video Live Stream
tmux split-window -t $SESSION
tmux select-layout -t $SESSION tiled
tmux select-pane -t $SESSION -T "ComfyUI Video (S2:8189)"
tmux send-keys -t $SESSION "echo '=== SPARK 2 ($SPARK2_IP) VIDEO LOGS ==='; ssh -o ConnectTimeout=5 ai-cc@'$SPARK2_IP' 'touch /home/ai-cc/Documents/projects/ComfyUI/comfy_video.log && tail -f -n 50 /home/ai-cc/Documents/projects/ComfyUI/comfy_video.log'" C-m

# Pane 2: Kiosk Frontend (Port 5000)
tmux split-window -t $SESSION
tmux select-layout -t $SESSION tiled
tmux select-pane -t $SESSION -T "Kiosk Frontend (5000)"
tmux send-keys -t $SESSION "sleep 4; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$PROJECT_DIR/kiosk_frontend' && python app.py" C-m

# Pane 3: Linux Receiver (Port 5001) pointing to Spark 2
tmux split-window -t $SESSION
tmux select-layout -t $SESSION tiled
tmux select-pane -t $SESSION -T "Receiver (5001)"
tmux send-keys -t $SESSION "sleep 5; export COMFY_VIDEO_ADDRESS='${SPARK2_IP}:${SPARK2_PORT}'; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$PROJECT_DIR/dgx_photobooth' && python linux_receiver.py" C-m

# Pane 4: Cloudflare Tunnel
tmux split-window -t $SESSION
tmux select-layout -t $SESSION tiled
tmux select-pane -t $SESSION -T "Cloudflare Tunnel"
tmux send-keys -t $SESSION "sleep 6; cd '$PROJECT_DIR/dgx_photobooth' && cloudflared tunnel --url $CLOUDFLARE_URL 2>&1 | tee tunnel.log" C-m

# Pane 5: Interactive Control Script
CTRL_SCRIPT="clear; echo '=========================================='; echo '  DUAL-SPARK PHOTOBOOTH CLUSTER RUNNING!'; echo '=========================================='; echo '  • Image Try-On : Spark 1 (Port 8188)'; echo '  • Video Gen    : Spark 2 (Port 8189)'; echo '  • Frontend     : http://localhost:5000'; echo '  • Receiver API : http://localhost:5001'; echo '=========================================='; echo '  To DETACH (leave running in background):'; echo '  Press: Ctrl+b, then d'; echo ''; echo '  To SHUT DOWN: Press Ctrl+C'; echo '=========================================='; trap 'tmux kill-session -t $SESSION; ssh ai-cc@$SPARK2_IP \"tmux kill-session -t comfy_video 2>/dev/null\"' EXIT INT TERM; sleep 2147483647"
tmux split-window -t $SESSION "bash -c \"$CTRL_SCRIPT\""
tmux select-layout -t $SESSION tiled

# Auto-attach to session unless running in background mode
if [ "$1" != "--daemon" ] && [ "$1" != "-d" ]; then
    tmux attach-session -t $SESSION
fi
