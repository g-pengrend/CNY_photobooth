#!/bin/bash
# ========================================================
#  Full Linux Launcher  —  SINGLE top-level entry point
# ------------------------------------------------------------
#  Detects the second Spark node WITHOUT hard-coding a single
#  address. It probes a fallback list, fastest-first, and uses
#  the first candidate that answers with a GPU:
#
#     1. Direct-peer IPs derived from any 192.168.*.1 link here
#        (the fast 200 Gbps / 10 Gbps in-band links).
#     2. Tailscale IP  (the always-reachable floor).
#     3. Tailscale mesh hostname.
#
#  The first that answers wins and is used for both SSH and the
#  video address. If none answer -> STANDALONE MODE.
#
#  Override everything with:  SPARK2_IP=1.2.3.4 ./start_fully_linux.sh
#
#  Usage:
#    ./start_fully_linux.sh            # launch and attach tmux
#    ./start_fully_linux.sh --check    # show what it would do (no launch)
#    ./start_fully_linux.sh --daemon   # launch in background (no attach)
# ========================================================

set -o pipefail

# Global logger function
log() {
    if [ "$1" = "-n" ]; then
        shift
        printf "%s" "$*"
    else
        printf "%s\n" "$*"
    fi
}

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMFY_DIR="${COMFY_DIR:-$HOME/Documents/projects/ComfyUI}"
CONDA_PROFILE="${CONDA_PROFILE:-$HOME/miniconda3/etc/profile.d/conda.sh}"

SPARK2_USER="${SPARK2_USER:-ai-cc}"
SPARK2_PORT=8189
STRONGER_NOTE=""
SESSION="photobooth"

# ---- qwen4 LLM server lifecycle --------------------------
# The photobooth needs the unified memory, so the qwen4 server
# (qwengine.service, :8083) is stopped on launch and restored
# on exit. Override with: QWEN4_SERVICE=other.service ./start_fully_linux.sh
QWEN4_SERVICE="${QWEN4_SERVICE:-qwengine.service}"

qwen4_unit_exists(){
    [ "$(systemctl --user show -p LoadState --value "$QWEN4_SERVICE" 2>/dev/null)" = "loaded" ]
}

qwen4_stop(){
    log "Stopping qwen4 ($QWEN4_SERVICE) to free memory for the photobooth..."
    if qwen4_unit_exists; then
        # Clean stop suppresses the unit's Restart=always; a bare pkill
        # would let systemd bring it back after RestartSec.
        systemctl --user stop "$QWEN4_SERVICE" 2>/dev/null || true
    fi
    # Also catch stray (non-service) instances.
    pkill -f 'qwengine-serve --model-dir' 2>/dev/null || true
}

qwen4_start(){
    if qwen4_unit_exists; then
        log "Restoring qwen4 ($QWEN4_SERVICE)..."
        systemctl --user start "$QWEN4_SERVICE" 2>/dev/null || true
    else
        log "⚠️ unit $QWEN4_SERVICE not found; qwen4 not restored."
    fi
}

# ---- 1. Build the candidate address list ------------------
CANDIDATES=()
# (a) explicit override, pinned highest
[ -n "${SPARK2_IP:-}" ] && CANDIDATES+=("$SPARK2_IP")
# (b) direct-peer IPs: any 192.168.*.1 link here -> try the .2 peer
while IFS= read -r cand; do
    [ -n "$cand" ] && CANDIDATES+=("$cand")
done < <(ip -4 -o addr show 2>/dev/null \
            | awk '{for(i=1;i<=NF;i++) if($i=="inet") print $(i+1)}' \
            | cut -d/ -f1 \
            | grep -E '^192\.168\.' \
            | sed 's/\.[0-9]*$/\.2/')
# (c) the always-available tailscale floor
CANDIDATES+=("100.88.106.76" "gx10-ce4a")

# de-dupe, preserve order
mapfile -t CANDIDATES < <(printf '%s\n' "${CANDIDATES[@]}" \
                          | awk 'NF{ if(!s[$0]++) print }')

# ---- 2. Probe each candidate for a GPU --------------------
probe_gpu(){   # $1 = address -> echoes GPU line, or empty
    if ping -c 1 -W 1 "$1" > /dev/null 2>&1; then
        ssh -o ConnectTimeout=3 -o BatchMode=yes "$SPARK2_USER@$1" \
            "nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>/dev/null" 2>/dev/null
    fi
}

declare -A GPU_REPLY=()
for cand in "${CANDIDATES[@]}"; do
    GPU_REPLY["$cand"]="$(probe_gpu "$cand")"
done

pick_node(){   # first candidate that answered -> its IP, else empty
    local cand
    for cand in "${CANDIDATES[@]}"; do
        [ -n "${GPU_REPLY[$cand]:-}" ] && { printf '%s' "$cand"; return 0; }
    done
    return 1
}

SPARK2_IP="$(pick_node)"

# ---- 2b. Probe Monarch cluster & local :8188 ----------------
DGXM_BIN="${DGXM_BIN:-$HOME/miniconda3/envs/comfy_spark/bin/dgxm}"
MONARCH_CONFIG="${DGXM_CLUSTER_TOML:-$HOME/.config/dgx-monarch/cluster.toml}"
MONARCH_PRESENT=0
MONARCH_WAS_UP=0
if [ -x "$DGXM_BIN" ] && [ -f "$MONARCH_CONFIG" ]; then
    MONARCH_PRESENT=1
    if "$DGXM_BIN" status 2>/dev/null | grep -q "worker_service=running"; then
        MONARCH_WAS_UP=1
    fi
fi

has_local_8188(){
    nc -z -w1 127.0.0.1 8188 2>/dev/null
}

comfy_8188_cmd(){
    if has_local_8188; then
        if systemctl --user is-active --quiet comfyui-spark-driver.service 2>/dev/null; then
            echo "echo 'Reusing existing ComfyUI on :8188 (systemd: comfyui-spark-driver.service)'; journalctl --user -u comfyui-spark-driver.service -f -n 50"
        else
            echo "echo 'Reusing existing ComfyUI already listening on :8188'; tail -f /dev/null"
        fi
    else
        echo "[ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$COMFY_DIR' && python main.py --cuda-malloc --fp8_e4m3fn-unet --port 8188 --listen 0.0.0.0 --front-end-version Comfy-Org/ComfyUI_frontend@1.59.1"
    fi
}

comfy_8190_cmd(){
    echo "[ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$COMFY_DIR' && python main.py --cuda-malloc --reserve-vram 16 --port 8190 --listen 0.0.0.0"
}

monarch_down_if_needed(){
    if [ "$MONARCH_WAS_UP" -eq 1 ]; then
        log "Monarch workers are running; pausing Monarch (dgxm down) for photobooth..."
        "$DGXM_BIN" down || true
    fi
}

monarch_up_if_needed(){
    if [ "$MONARCH_WAS_UP" -eq 1 ] && [ -x "$DGXM_BIN" ]; then
        log "Restoring Monarch workers (dgxm up --no-sync)..."
        if command -v systemd-run >/dev/null 2>&1; then
            systemd-run --user -p KillMode=none --wait "$DGXM_BIN" up --no-sync || "$DGXM_BIN" up --no-sync || true
        else
            "$DGXM_BIN" up --no-sync || true
        fi
    fi
}

MODE="standalone"
VIDEO_NODE="local"
COMFY_VIDEO_ADDRESS="localhost:${SPARK2_PORT}"

if [ -n "$SPARK2_IP" ]; then
    MODE="dual"
    VIDEO_NODE="$SPARK2_IP"
    COMFY_VIDEO_ADDRESS="${SPARK2_IP}:${SPARK2_PORT}"
    remote_gpu="${GPU_REPLY[$SPARK2_IP]}"
    local_gpu="$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>/dev/null)"
    if [ "$local_gpu" != "$remote_gpu" ]; then
        STRONGER_NOTE="Remote GPU is a DIFFERENT device than this node."
    else
        STRONGER_NOTE="Remote GPU matches this node (identical GB10)."
    fi
fi

# ---- 3. Dry-run: show the decision and stop ---------------
if [ "${1:-}" = "--check" ]; then
    log "==== launcher decision ===="
    log "  This node  : $(hostname)   [${local_gpu:-<no GPU>}]"
    log "  Port 8188  : $(has_local_8188 && echo 'already listening (will reuse)' || echo 'not listening (will start)')"
    if [ "$MONARCH_WAS_UP" -eq 1 ]; then
        log "  Monarch    : active (will run dgxm down on start, dgxm up on Ctrl+C)"
    elif [ "$MONARCH_PRESENT" -eq 1 ]; then
        log "  Monarch    : configured (currently stopped)"
    else
        log "  Monarch    : not configured"
    fi
    if qwen4_unit_exists; then
        log "  qwen4      : $QWEN4_SERVICE loaded (stops on launch, restored on exit)"
    else
        log "  qwen4      : $QWEN4_SERVICE unit not found (stray qwengine-serve still killed)"
    fi
    log "  Candidates probed (first answer wins):"
    for cand in "${CANDIDATES[@]}"; do
        if [ -n "${GPU_REPLY[$cand]:-}" ]; then
            log "    * $cand  -> GPU: ${GPU_REPLY[$cand]}"
        else
            log "    * $cand  -> no reply"
        fi
    done
    if [ -n "$SPARK2_IP" ]; then
        log "  => MODE    : dual          (video -> ${SPARK2_IP}:${SPARK2_PORT})"
        log "  Video node : ${SPARK2_IP}  (dialing ${COMFY_VIDEO_ADDRESS})"
        log "  Note       : ${STRONGER_NOTE}"
    else
        log "  => MODE    : standalone    (no node answered -> local only)"
    fi
    exit 0
fi

clean_start_purge(){
    log "🧹 Preparing clean Photobooth start..."
    # Stop existing local ComfyUI so Photobooth starts with fresh flags/memory
    if systemctl --user is-active --quiet comfyui-spark-driver.service 2>/dev/null; then
        systemctl --user stop comfyui-spark-driver.service 2>/dev/null || true
    fi
    tmux kill-session -t comfy_qwen8190 2>/dev/null || true
    pkill -f 'main\.py.*--port 81(88|89|90)' 2>/dev/null || true
    if [ "$MODE" = "dual" ] && [ -n "${SPARK2_IP:-}" ]; then
        ssh -o ConnectTimeout=3 "$SPARK2_USER@$SPARK2_IP" \
            "tmux kill-session -t comfy_video 2>/dev/null || true; pkill -f 'main\.py.*--port ${SPARK2_PORT}' 2>/dev/null || true" || true
    fi
    # Stop Qwen3.8 judge container if running (~55 GiB unified memory)
    if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'gbrain-nightly-judge'; then
        log "Stopping gbrain-nightly-judge to free unified memory..."
        docker stop gbrain-nightly-judge >/dev/null 2>&1 || true
    fi
    # Stop the qwen4 LLM server so the booth gets the unified memory
    qwen4_stop
    # Flush lingering swap and page cache if passwordless sudo is available
    sudo -n sh -c 'sync; echo 3 > /proc/sys/vm/drop_caches' 2>/dev/null || true
    sudo -n swapoff -a 2>/dev/null && sudo -n swapon -a 2>/dev/null || true
    sleep 1
}

# ============================================================
#  CLUSTER MODE  (video offloaded to the remote node)
# ============================================================
launch_dual(){
    log "========================================================"
    log "  🚀 DUAL-SPARK CLUSTER  (video -> $VIDEO_NODE)"
    log "========================================================"

    monarch_down_if_needed

    # Start ComfyUI video on the remote node and wait for its port.
    log "Ensuring ComfyUI Video runs on $VIDEO_NODE..."
    ssh -o ConnectTimeout=5 "$SPARK2_USER@$SPARK2_IP" \
        "if [ -f /home/ai-cc/Documents/projects/ComfyUI/start_video_server.sh ]; then bash /home/ai-cc/Documents/projects/ComfyUI/start_video_server.sh --daemon; elif [ -f /home/ai-cc/comfy_backup_untracked/start_video_server.sh ]; then bash /home/ai-cc/comfy_backup_untracked/start_video_server.sh --daemon; else echo 'start_video_server.sh not found' >&2; exit 1; fi"

    log -n "Waiting for video port ${SPARK2_PORT} on $VIDEO_NODE... "
    WAIT=0
    while [ $WAIT -lt 15 ]; do
        if nc -z -w1 "$SPARK2_IP" "$SPARK2_PORT" 2>/dev/null; then log "READY"; break; fi
        sleep 1; ((WAIT++))
    done
    [ $WAIT -ge 15 ] && log "⚠️ port not responding yet; continuing..."

    # Disable MPS on Spark 1 (Single image workload needs no MPS)
    echo quit | nvidia-cuda-mps-control 2>/dev/null || true
    sudo pkill -9 nvidia-cuda-mps 2>/dev/null || true
    sudo rm -rf /tmp/nvidia-mps /tmp/nvidia-log 2>/dev/null || true

    tmux kill-session -t "$SESSION" 2>/dev/null || true
    sleep 0.5
    tmux new-session -d -s "$SESSION" -n "Cluster"

    # Pane 0: Image ComfyUI (8188) on this node (reuse if already listening)
    tmux select-pane -t "$SESSION:0" -T "ComfyUI Image (S1:8188)"
    tmux send-keys -t "$SESSION:0" "$(comfy_8188_cmd)" C-m

    # Pane 1: Spark 2 ComfyUI Video Live Stream
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.1" -T "ComfyUI Video (S2:8189)"
    tmux send-keys -t "$SESSION:0.1" \
      "echo '=== SPARK 2 ($SPARK2_IP) VIDEO LOGS ==='; ssh -o ConnectTimeout=5 $SPARK2_USER@'$SPARK2_IP' 'touch /home/ai-cc/Documents/projects/ComfyUI/comfy_video.log && tail -f -n 50 /home/ai-cc/Documents/projects/ComfyUI/comfy_video.log'" C-m

    # Pane 2: Frontend (5000)
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.2" -T "Kiosk Frontend (5000)"
    tmux send-keys -t "$SESSION:0.2" \
      "sleep 4; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$PROJECT_DIR/kiosk_frontend' && python app.py" C-m

    # Pane 3: Receiver (5001) -> dials the remote video node
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.3" -T "Receiver (5001)"
    tmux send-keys -t "$SESSION:0.3" \
      "sleep 5; export COMFY_VIDEO_ADDRESS='${COMFY_VIDEO_ADDRESS}'; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$PROJECT_DIR/dgx_photobooth' && python linux_receiver.py" C-m

    # Pane 4: Cloudflare tunnel
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.4" -T "Cloudflare Tunnel"
    tmux send-keys -t "$SESSION:0.4" \
      "sleep 6; cd '$PROJECT_DIR/dgx_photobooth' && cloudflared tunnel --url http://localhost:5001 2>&1 | tee tunnel.log" C-m

    # Pane 5: Spark 1 ComfyUI Qwen 2.1 (8190)
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.5" -T "ComfyUI Qwen (S1:8190)"
    tmux send-keys -t "$SESSION:0.5" "$(comfy_8190_cmd)" C-m

    # Pane 6: Control script
    chmod +x "$PROJECT_DIR/deploy/linux_mac/cluster_control.sh"
    tmux split-window -t "$SESSION:0" "MONARCH_WAS_UP='$MONARCH_WAS_UP' DGXM_BIN='$DGXM_BIN' SPARK2_IP='$SPARK2_IP' SPARK2_USER='$SPARK2_USER' QWEN4_SERVICE='$QWEN4_SERVICE' '$PROJECT_DIR/deploy/linux_mac/cluster_control.sh' dual"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.6" -T "Control Panel (Ctrl+C to Stop)"

    log ""
    log "========================================================"
    log "  ✅ Dual-Spark cluster is RUNNING!"
    log "   * Kiosk Frontend & Studio: http://localhost:5000"
    log "   * Receiver API:            http://localhost:5001"
    log "   * Spark 1 ComfyUI Image:   http://localhost:8188"
    log "   * Spark 1 ComfyUI Qwen2.1: http://localhost:8190"
    log "   * Video node ComfyUI:      http://${COMFY_VIDEO_ADDRESS}"
    log "   * Dashboard:               tmux attach -t $SESSION"
    log "========================================================"

    if [ "${1:-}" != "--daemon" ] && [ "${1:-}" != "-d" ] && [ "${1:-}" != "--no-attach" ]; then
        tmux attach-session -t "$SESSION"
    fi
}

# ============================================================
#  STANDALONE MODE  (everything on this box)
# ============================================================
launch_standalone(){
    log "========================================================"
    log "  STANDALONE MODE  — everything on $(hostname)"
    log "========================================================"

    monarch_down_if_needed

    # No MPS started (each node keeps 100% dedicated GPU);
    # clean any leftover MPS just in case.
    echo quit | nvidia-cuda-mps-control 2>/dev/null || true
    sudo pkill -9 nvidia-cuda-mps 2>/dev/null || true
    sudo rm -rf /tmp/nvidia-mps /tmp/nvidia-log 2>/dev/null || true

    tmux kill-session -t "$SESSION" 2>/dev/null || true
    sleep 0.5
    tmux new-session -d -s "$SESSION" -n "Servers"

    # Image ComfyUI (8188) local (reuse if already listening)
    tmux select-pane -t "$SESSION:0" -T "ComfyUI Image (8188)"
    tmux send-keys -t "$SESSION:0" "$(comfy_8188_cmd)" C-m

    # Video ComfyUI (8189) local
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.1" -T "ComfyUI Video (8189)"
    tmux send-keys -t "$SESSION:0.1" \
      "sleep 2; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$COMFY_DIR' && python main.py --cuda-malloc --gpu-only --fp8_e4m3fn-unet --port 8189 --listen" C-m

    # Frontend (5000)
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.2" -T "Kiosk Frontend (5000)"
    tmux send-keys -t "$SESSION:0.2" \
      "sleep 4; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$PROJECT_DIR/kiosk_frontend' && python app.py" C-m

    # Receiver (5001) -> dials local video
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.3" -T "Receiver (5001)"
    tmux send-keys -t "$SESSION:0.3" \
      "sleep 5; export COMFY_VIDEO_ADDRESS='localhost:${SPARK2_PORT}'; [ -f '$CONDA_PROFILE' ] && source '$CONDA_PROFILE' && conda activate comfy_spark 2>/dev/null || conda activate comfyui 2>/dev/null; cd '$PROJECT_DIR/dgx_photobooth' && python linux_receiver.py" C-m

    # Cloudflare tunnel
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.4" -T "Cloudflare Tunnel"
    tmux send-keys -t "$SESSION:0.4" \
      "sleep 6; cd '$PROJECT_DIR/dgx_photobooth' && cloudflared tunnel --url http://localhost:5001 2>&1 | tee tunnel.log" C-m

    # Qwen 2.1 ComfyUI (8190) local
    tmux split-window -t "$SESSION:0"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.5" -T "ComfyUI Qwen (8190)"
    tmux send-keys -t "$SESSION:0.5" "$(comfy_8190_cmd)" C-m

    # Control script
    chmod +x "$PROJECT_DIR/deploy/linux_mac/cluster_control.sh"
    tmux split-window -t "$SESSION:0" "MONARCH_WAS_UP='$MONARCH_WAS_UP' DGXM_BIN='$DGXM_BIN' QWEN4_SERVICE='$QWEN4_SERVICE' '$PROJECT_DIR/deploy/linux_mac/cluster_control.sh' standalone"
    tmux select-layout -t "$SESSION" tiled
    tmux select-pane -t "$SESSION:0.6" -T "Control Panel (Ctrl+C to Stop)"

    log ""
    log "========================================================"
    log "  ✅ Standalone system is RUNNING!"
    log "   * Kiosk Frontend & Studio: http://localhost:5000"
    log "   * Receiver API:            http://localhost:5001"
    log "   * ComfyUI Image:           http://localhost:8188"
    log "   * ComfyUI Qwen 2.1:        http://localhost:8190"
    log "   * ComfyUI Video:           http://localhost:8189"
    log "   * Dashboard:               tmux attach -t $SESSION"
    log "========================================================"

    if [ "${1:-}" != "--daemon" ] && [ "${1:-}" != "-d" ] && [ "${1:-}" != "--no-attach" ]; then
        tmux attach-session -t "$SESSION"
    fi
}

# ---- 4. Dispatch -------------------------------------------
trap 'qwen4_start; monarch_up_if_needed; exit 130' INT TERM
clean_start_purge
case "$MODE" in
    dual)          launch_dual "$@" ;;
    standalone)    launch_standalone "$@" ;;
esac
