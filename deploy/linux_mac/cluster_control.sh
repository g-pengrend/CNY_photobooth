#!/bin/bash
# ========================================================
# Photobooth Control Panel & Shutdown Trap
# Catches Ctrl+C in tmux and cleanly terminates all
# local and remote cluster services.
# ========================================================

SESSION="${SESSION:-photobooth}"
SPARK2_IP="${SPARK2_IP:-192.168.200.2}"
SPARK2_USER="${SPARK2_USER:-ai-cc}"
MODE="${1:-dual}"

shutdown() {
    echo ""
    echo "=========================================="
    echo "  🛑 SHUTTING DOWN PHOTOBOOTH SERVICES..."
    echo "=========================================="
    if [ "$MODE" = "dual" ] && [ -n "$SPARK2_IP" ] && [ "$SPARK2_IP" != "localhost" ]; then
        echo "Stopping ComfyUI Video on Spark 2 ($SPARK2_IP)..."
        ssh -o ConnectTimeout=3 "$SPARK2_USER@$SPARK2_IP" "tmux kill-session -t comfy_video 2>/dev/null || true; pkill -f 'main\.py.*--port 8189' 2>/dev/null || true" || true
    fi
    if [ "${MONARCH_WAS_UP:-0}" = "1" ] && [ -x "${DGXM_BIN:-}" ]; then
        echo "Restoring Monarch cluster workers (dgxm up --no-sync)..."
        if command -v systemd-run >/dev/null 2>&1; then
            systemd-run --user -p KillMode=none --wait "$DGXM_BIN" up --no-sync || "$DGXM_BIN" up --no-sync || true
        else
            "$DGXM_BIN" up --no-sync || true
        fi
    fi
    echo "Stopping all local services on Spark 1 & flushing memory..."
    tmux kill-session -t comfy_qwen8190 2>/dev/null || true
    pkill -f 'main\.py.*--port 81(88|89|90)' 2>/dev/null || true
    sudo -n sh -c 'sync; echo 3 > /proc/sys/vm/drop_caches' 2>/dev/null || true
    sudo -n swapoff -a 2>/dev/null && sudo -n swapon -a 2>/dev/null || true
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    exit 0
}

# Trap INT (Ctrl+C), TERM, and EXIT
trap shutdown INT TERM EXIT

clear
echo "=========================================="
if [ "$MODE" = "dual" ]; then
    echo "  🚀 DUAL-SPARK PHOTOBOOTH RUNNING!"
    echo "=========================================="
    echo "  • Image Try-On : Spark 1 (Port 8188)"
    echo "  • Video Gen    : Spark 2 (Port 8189)"
    echo "  • Frontend     : http://localhost:5000"
    echo "  • Receiver API : http://localhost:5001"
else
    echo "  📦 STANDALONE PHOTOBOOTH RUNNING!"
    echo "=========================================="
    echo "  • Image Try-On : Local (Port 8188)"
    echo "  • Video Gen    : Local (Port 8189)"
    echo "  • Frontend     : http://localhost:5000"
    echo "  • Receiver API : http://localhost:5001"
fi
echo "=========================================="
echo "  To DETACH (leave running in background):"
echo "  Press: Ctrl+b, then d"
echo ""
echo "  To SHUT DOWN ALL SERVICES:"
echo "  Press: Ctrl+C"
echo "=========================================="

while true; do
    sleep 3600 &
    wait $!
done
