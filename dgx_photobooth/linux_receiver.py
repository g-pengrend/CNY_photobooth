import os
import sys
import json
import base64
import time
import random
import threading
import urllib.request
import urllib.error
import io
import socket
import qrcode
from flask import Flask, request, jsonify, render_template, send_from_directory, send_file
from werkzeug.utils import secure_filename
import platform
import subprocess

# Fix Windows console encoding for Unicode/emoji characters
if sys.stdout and hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
if sys.stderr and hasattr(sys.stderr, 'reconfigure'):
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')

from config import COMFY_OUTPUT_DIR, COMFY_SERVER_ADDRESS, print_config, get_local_ip

# --- Configuration ---
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", 5001))
base_dir = os.path.dirname(os.path.abspath(__file__))
UPLOAD_FOLDER = os.path.join(base_dir, 'remote_received_files')
OUTPUT_FOLDER = os.path.join(base_dir, 'remote_outputs')

# Global Settings
PUBLIC_URL = os.environ.get("PUBLIC_URL", "http://localhost:5001").rstrip('/') 

# Ensure directories exist
os.makedirs(UPLOAD_FOLDER, exist_ok=True)
os.makedirs(OUTPUT_FOLDER, exist_ok=True)

app = Flask(__name__, template_folder=os.path.join(base_dir, 'templates'))

# --- Global State ---
JOBS_FILE = os.path.join(base_dir, 'jobs_history.json')
JOBS = []  # List of dicts
JOBS_LOCK = threading.Lock()


def _save_jobs_locked():
    """Persist JOBS to disk atomically (caller must hold JOBS_LOCK)."""
    tmp_path = f"{JOBS_FILE}.tmp"
    try:
        with open(tmp_path, 'w', encoding='utf-8') as f:
            json.dump(JOBS, f, indent=2)
        os.replace(tmp_path, JOBS_FILE)
    except Exception as e:
        print(f"⚠️ Failed to save jobs history: {e}")


def _load_jobs():
    """Load persisted JOBS from disk on startup."""
    if not os.path.exists(JOBS_FILE):
        return []
    try:
        with open(JOBS_FILE, 'r', encoding='utf-8') as f:
            data = json.load(f)
        if isinstance(data, list):
            print(f"📂 Loaded {len(data)} persisted jobs from {JOBS_FILE}")
            return data
    except Exception as e:
        print(f"⚠️ Failed to load jobs history: {e}")
    return []


JOBS = _load_jobs()

# --- ComfyUI Helper Functions ---
def queue_prompt(prompt, workflow=None):
    payload = {"prompt": prompt}
    if workflow:
        payload["extra_data"] = {"extra_pnginfo": {"workflow": workflow}}
        
    data = json.dumps(payload).encode('utf-8')
    req = urllib.request.Request(f"http://{COMFY_SERVER_ADDRESS}/prompt", data=data, headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req) as response:
            return json.loads(response.read())
    except urllib.error.HTTPError as e:
        print(f"ComfyUI Error: {e.code} - {e.reason}")
        return None
    except Exception as e:
        print(f"Connection Error: {e}")
        return None

def get_history(prompt_id):
    try:
        with urllib.request.urlopen(f"http://{COMFY_SERVER_ADDRESS}/history/{prompt_id}") as response:
            return json.loads(response.read())
    except Exception as e:
        return None

def load_workflow(filename):
    try:
        with open(filename, 'r', encoding='utf-8') as file:
            return json.load(file)
    except FileNotFoundError:
        print(f"❌ Error: Workflow file '{filename}' not found.")
        return None

def encode_image_to_base64(image_path):
    with open(image_path, "rb") as image_file:
        return base64.b64encode(image_file.read()).decode('utf-8')

# --- Helper for Status Checking ---
def find_video_in_outputs(outputs):
    """
    Scans the ComfyUI outputs dictionary for any video file.
    Returns the relative path (subfolder/filename) if found, else None.
    """
    if not outputs:
        return None

    for node_id, output_data in outputs.items():
        # files to check from different keys
        candidates = []
        if 'videos' in output_data: candidates.extend(output_data['videos'])
        if 'gifs' in output_data: candidates.extend(output_data['gifs'])
        if 'images' in output_data: candidates.extend(output_data['images'])
        
        for file_info in candidates:
            fname = file_info.get('filename', '')
            sub = file_info.get('subfolder', '')
            
            if fname.lower().endswith(('.mp4', '.mov', '.webm', '.mkv', '.avi', '.gif')):
                return f"{sub}/{fname}" if sub else fname
                
    return None

# --- Cloudflare Tunnel Monitor ---
def monitor_tunnel_log():
    global PUBLIC_URL
    import time, re, os
    
    log_file = "tunnel.log"
    print("🔍 Starting Cloudflare Tunnel monitor...")
    
    while True:
        try:
            if os.path.exists(log_file):
                with open(log_file, 'r') as f:
                    content = f.read()
                    # Pattern for: https://<random>.trycloudflare.com
                    match = re.search(r"https://[a-zA-Z0-9-]+\.trycloudflare\.com", content)
                    if match:
                        found_url = match.group(0)
                        if found_url != PUBLIC_URL:
                            PUBLIC_URL = found_url
                            print(f"🌍 Auto-detected Cloudflare URL: {PUBLIC_URL}")
            # Check every 5 seconds
            time.sleep(5)
        except Exception as e:
            print(f"⚠️ Error reading tunnel log: {e}")
            time.sleep(10)

# Start monitor thread
tunnel_thread = threading.Thread(target=monitor_tunnel_log, daemon=True)
tunnel_thread.start()

# --- Background Status Checker ---
def check_comfy_status():
    while True:
        try:
            with JOBS_LOCK:
                # Get a snapshot of pending jobs
                pending_jobs = [j for j in JOBS if j['status'] == 'pending']
            
            for job in pending_jobs:
                prompt_id = job.get('prompt_id') or job.get('id')
                if not prompt_id:
                    continue
                history = get_history(prompt_id)
                
                # Check if history exists for this prompt_id
                if history and prompt_id in history:
                    # Job is done
                    outputs = history[prompt_id].get('outputs', {})
                    
                    found_video = find_video_in_outputs(outputs)

                    # Update status
                    with JOBS_LOCK:
                        changed = False
                        for j in JOBS:
                            if j['id'] == prompt_id:
                                if found_video:
                                    j['video_filename'] = found_video
                                    j['status'] = 'completed'
                                    changed = True
                                    print(f"🎉 Job {prompt_id} completed. Video: {found_video}")
                                else:
                                    j['status'] = 'failed'
                                    changed = True
                                    print(f"⚠️ Job {prompt_id} finished but no video output found.")
                        if changed:
                            _save_jobs_locked()
                                    
        except Exception as e:
            print(f"Status check loop error: {e}")
            
        time.sleep(2)

# Start background thread
status_thread = threading.Thread(target=check_comfy_status, daemon=True)
status_thread.start()

# --- Clothes Style Mapping ---
# Format: "Code": {"desc": "...", "lighting": "..."}
# --- Clothes mapping is now loaded dynamically from dgx_photobooth/templates/themes/<theme>/clothes_mapping.json ---

def trigger_linux_workflow(uploaded_path, generated_path, orig_filename, gen_filename, theme="cny", job_entry=None):
    print(f"🚀 Starting Linux Workflow execution for theme {theme}...")
    
    base_dir = os.path.dirname(os.path.abspath(__file__))
    theme_clean = (theme or "cny").strip().lower()
    video_engine = os.environ.get("VIDEO_ENGINE", "minimax_h3").strip().lower()
    h3_template = os.path.join(base_dir, "templates", "FLF_MiniMax_H3_API.json")

    theme_workflow_map = {
        "hariraya": "FLF_workflowAPI(HR).json",
        "uits": "FLF_workflowAPI(UITS).json",
        "ndp2026": "FLF_workflowAPI(NDP2026).json",
        "cny": "FLF_workflowAPI(CNY).json"
    }

    workflow_file = None
    if video_engine != "wan" and os.path.exists(h3_template):
        workflow_file = h3_template
    elif theme_clean in theme_workflow_map:
        wf_path = os.path.join(base_dir, "templates", "themes", theme_clean, theme_workflow_map[theme_clean])
        if os.path.exists(wf_path):
            workflow_file = wf_path

    if not workflow_file:
        theme_dir = os.path.join(base_dir, "templates", "themes", theme_clean)
        if os.path.exists(theme_dir):
            for fname in os.listdir(theme_dir):
                if fname.lower().endswith(".json") and ("workflow" in fname.lower()):
                    workflow_file = os.path.join(theme_dir, fname)
                    break

    if not workflow_file or not os.path.exists(workflow_file):
        workflow_file = os.path.join(base_dir, "templates", "themes", "cny", "FLF_workflowAPI(CNY).json")
        
    workflow = load_workflow(workflow_file)
    if not workflow:
        if job_entry:
            with JOBS_LOCK:
                job_entry["status"] = "failed"
                job_entry["error"] = f"Workflow file not found: {workflow_file}"
                _save_jobs_locked()
        return False
    
    try:
        original_b64 = encode_image_to_base64(uploaded_path)
        generated_b64 = encode_image_to_base64(generated_path)
        
        # --- Prompt Injection Logic ---
        import re
        style_match = re.search(r"([CO]\d+)", gen_filename, re.IGNORECASE)
        
        # Load theme-specific clothes mapping, with fallback to master
        clothes_mapping_file = os.path.join(base_dir, "templates", "themes", theme, "clothes_mapping.json")
        master_mapping_file = os.path.join(base_dir, "templates", "themes", "master", "clothes_mapping.json")
        clothes_mapping = {}
        if os.path.exists(clothes_mapping_file):
            try:
                with open(clothes_mapping_file, 'r', encoding='utf-8') as f:
                    clothes_mapping = json.load(f)
            except Exception as e:
                print(f"⚠️ Error reading {clothes_mapping_file}: {e}")
        else:
            print(f"⚠️ Warning: Clothes mapping file not found at {clothes_mapping_file}")

        # Fallback to master mapping for unmapped codes
        if os.path.exists(master_mapping_file):
            try:
                with open(master_mapping_file, 'r', encoding='utf-8') as f:
                    master_mapping = json.load(f)
                    for k, v in master_mapping.items():
                        if k not in clothes_mapping:
                            clothes_mapping[k] = v
            except Exception as e:
                print(f"⚠️ Error reading master mapping: {e}")

        style_desc = ""
        lighting_desc = ""
        if style_match:
            raw_code = style_match.group(1).upper()
            # Try exact code, then normalized zero-padded code (e.g. C1 -> C01)
            prefix = raw_code[0]
            num_part = raw_code[1:]
            padded_code = f"{prefix}{int(num_part):02d}" if num_part.isdigit() else raw_code
            unpadded_code = f"{prefix}{int(num_part)}" if num_part.isdigit() else raw_code

            style_data = clothes_mapping.get(raw_code) or clothes_mapping.get(padded_code) or clothes_mapping.get(unpadded_code)
            
            if style_data:
                style_desc = style_data.get("desc", "")
                # Defensively strip any studio boilerplate if legacy descriptions exist
                style_desc = re.sub(r'^.*?featuring\s+', '', style_desc, flags=re.IGNORECASE)
                style_desc = re.sub(r'The outfit is displayed to maintain.*$', '', style_desc, flags=re.IGNORECASE | re.DOTALL)
                style_desc = re.sub(r'No human hands.*$', '', style_desc, flags=re.IGNORECASE)
                style_desc = re.sub(r'isolated on a solid.*$', '', style_desc, flags=re.IGNORECASE | re.DOTALL).strip()
                lighting_desc = style_data.get("lighting", "Cinematic lighting")
                print(f"  - Detected Style Code: {raw_code} (Resolved as {padded_code})")
                print(f"    -> Desc: '{style_desc}'")
                print(f"    -> Lighting: '{lighting_desc}'")
        else:
            print("  - No Style Code (C01-C12) found in filename. Using theme morph defaults.")

        is_h3_workflow = any(
            isinstance(nd, dict) and nd.get("class_type") == "MiniMaxH3ImageToVideo"
            for nd in workflow.values()
        )
        if is_h3_workflow:
            from morph_prompt_builder import (
                load_theme_morph_config,
                build_minimax_h3_morph_prompt,
                inject_prompt_into_workflow,
            )

            h3_length = 90
            for nd in workflow.values():
                if isinstance(nd, dict) and nd.get("class_type") == "MiniMaxH3ImageToVideo":
                    h3_length = int(nd.get("inputs", {}).get("length", 90) or 90)
                    break

            duration_sec = round(h3_length / 24.0, 2)
            theme_morph_cfg = load_theme_morph_config(base_dir, theme_clean)
            h3_prompt = build_minimax_h3_morph_prompt(
                theme_morph_cfg,
                style_desc=style_desc,
                outfit_lighting=lighting_desc,
                duration_sec=duration_sec,
            )
            seed = random.randint(1, 2**31 - 1)
            injected, h3_node_id = inject_prompt_into_workflow(workflow, h3_prompt, seed=seed)
            print(f"  - Injected MiniMax H3 morph prompt ({theme_morph_cfg.get('morphStyle')}) into Node #{h3_node_id} (seed={seed})")
        elif style_desc or lighting_desc:
            # Dynamically find the Wan CLIPTextEncode node containing placeholders
            injected = False
            for node_id, node_data in workflow.items():
                if node_data.get("class_type") == "CLIPTextEncode" and "inputs" in node_data and "text" in node_data["inputs"]:
                    text = node_data["inputs"]["text"]
                    if '"style_type"' in text or '"lighting"' in text:
                        text = text.replace('"style_type"', style_desc)
                        text = text.replace('"lighting"', lighting_desc)
                        workflow[node_id]["inputs"]["text"] = text
                        print(f"  - Injected style & lighting description into Node #{node_id}")
                        injected = True

            if not injected:
                print("  - No Style placeholders found in any CLIPTextEncode node.")

        # Node #106: Original
        if "106" in workflow and "inputs" in workflow["106"]:
            workflow["106"]["inputs"]["base64_data"] = original_b64

        # Node #107: Generated
        if "107" in workflow and "inputs" in workflow["107"]:
            workflow["107"]["inputs"]["base64_data"] = generated_b64

        # Dynamically find the Video save node
        job_uid = f"{int(time.time())}_{random.randint(1000,9999)}"
        video_prefix = f"video/job_{job_uid}"
        
        video_node_found = False
        for node_id, node_data in workflow.items():
            class_type = node_data.get("class_type", "")
            if class_type in ["VHS_VideoCombine", "SaveVideo", "SaveAnimatedWEBP"]:
                if "inputs" in node_data:
                    print(f"  - Updating Node #{node_id} ({class_type}) with prefix: {video_prefix}")
                    workflow[node_id]["inputs"]["filename_prefix"] = video_prefix
                    video_node_found = True
                    break
                    
        if not video_node_found:
             print("⚠️ Warning: No video save node found in workflow. Video tracking will fail.")
            
        print("  - Queuing workflow to ComfyUI (with metadata)...")
        response = queue_prompt(workflow, workflow)
        
        if response and 'prompt_id' in response:
            prompt_id = response['prompt_id']
            print(f"✅ Workflow queued! Prompt ID: {prompt_id}")
            
            if job_entry:
                with JOBS_LOCK:
                    job_entry["id"] = prompt_id
                    job_entry["prompt_id"] = prompt_id
                    job_entry["status"] = "pending"
                    _save_jobs_locked()
            else:
                new_job = {
                    "id": prompt_id,
                    "prompt_id": prompt_id,
                    "status": "pending",
                    "original_filename": orig_filename,
                    "generated_filename": gen_filename,
                    "video_filename": None,
                    "timestamp": time.time()
                }
                with JOBS_LOCK:
                    JOBS.append(new_job)
                    _save_jobs_locked()
                
            return True
        else:
            print("❌ Failed to queue workflow to ComfyUI.")
            if job_entry:
                with JOBS_LOCK:
                    job_entry["status"] = "failed"
                    job_entry["error"] = "Failed to connect to ComfyUI or invalid prompt response."
                    _save_jobs_locked()
            return False
            
    except Exception as e:
        print(f"❌ Error preparing workflow: {e}")
        if job_entry:
            with JOBS_LOCK:
                job_entry["status"] = "failed"
                job_entry["error"] = str(e)
                _save_jobs_locked()
        return False

# get_local_ip is now imported from config.py

# --- Flask Routes ---

@app.route('/')
def index():
    local_ip = get_local_ip()
    return render_template('receiver_index.html', local_ip=local_ip)

@app.route('/health', methods=['GET'])
def health():
    return jsonify({"status": "healthy", "system": "Linux Receiver"}), 200

# API to get/set settings (Public URL)
@app.route('/api/settings', methods=['GET', 'POST'])
def handle_settings():
    global PUBLIC_URL
    if request.method == 'POST':
        data = request.json
        if 'public_url' in data:
            PUBLIC_URL = data['public_url'].rstrip('/')
            print(f"🌍 Public URL updated to: {PUBLIC_URL}")
            return jsonify({"status": "success", "public_url": PUBLIC_URL})
    
    return jsonify({"public_url": PUBLIC_URL})

@app.route('/api/jobs')
def get_jobs():
    with JOBS_LOCK:
        return jsonify(JOBS)

@app.route('/uploads/<path:filename>')
def serve_uploads(filename):
    as_attachment = request.args.get('download', '0') == '1'
    return send_from_directory(UPLOAD_FOLDER, filename, as_attachment=as_attachment)

@app.route('/videos/<path:filename>')
def serve_videos(filename):
    # This serves from the ComfyUI output directory if it exists locally
    local_path = os.path.join(COMFY_OUTPUT_DIR, filename) if COMFY_OUTPUT_DIR else None
    if local_path and os.path.exists(local_path):
        as_attachment = request.args.get('download', '0') == '1'
        return send_from_directory(COMFY_OUTPUT_DIR, filename, as_attachment=as_attachment)
    
    # Fallback: Stream/Proxy the file from the remote ComfyUI server
    # ComfyUI serves output files via /view?filename=...&subfolder=...&type=output
    subfolder = ""
    actual_filename = filename
    
    # Normalize path separators
    normalized_path = filename.replace('\\', '/')
    if '/' in normalized_path:
        parts = normalized_path.split('/')
        subfolder = '/'.join(parts[:-1])
        actual_filename = parts[-1]
        
    comfy_view_url = f"http://{COMFY_SERVER_ADDRESS}/view?filename={actual_filename}&subfolder={subfolder}&type=output"
    print(f"🔗 [Proxy] Streaming video from remote ComfyUI: {comfy_view_url}")
    
    try:
        req = urllib.request.urlopen(comfy_view_url)
        from flask import Response
        return Response(
            req.read(),
            status=req.status,
            headers=dict(req.headers)
        )
    except Exception as e:
        print(f"❌ [Proxy] Error streaming remote video: {e}")
        return f"Video not found on remote ComfyUI: {e}", 404

@app.route('/receive_workflow_data', methods=['POST'])
def receive_workflow_data():
    if 'original_image' not in request.files or 'generated_image' not in request.files:
        return jsonify({"error": "Missing image files"}), 400

    original_file = request.files['original_image']
    generated_file = request.files['generated_image']
    
    timestamp = int(time.time())
    orig_f = secure_filename(original_file.filename)
    gen_f = secure_filename(generated_file.filename)
    
    orig_filename = f"received_{timestamp}_orig_{orig_f}"
    gen_filename = f"received_{timestamp}_gen_{gen_f}"
    
    orig_path = os.path.join(UPLOAD_FOLDER, orig_filename)
    gen_path = os.path.join(UPLOAD_FOLDER, gen_filename)
    
    original_file.save(orig_path)
    generated_file.save(gen_path)
    
    theme = request.form.get('theme', 'cny')
    
    print(f"Files received: {orig_filename}, {gen_filename}, Theme: {theme}")
    
    # Create job entry immediately so it renders on port 5001 gallery right away
    job_uid = f"job_{timestamp}_{random.randint(1000, 9999)}"
    job_entry = {
        "id": job_uid,
        "prompt_id": None,
        "status": "pending",
        "theme": theme,
        "original_filename": orig_filename,
        "generated_filename": gen_filename,
        "video_filename": None,
        "timestamp": time.time()
    }
    with JOBS_LOCK:
        JOBS.append(job_entry)
        _save_jobs_locked()

    thread = threading.Thread(target=trigger_linux_workflow, args=(orig_path, gen_path, orig_filename, gen_filename, theme, job_entry))
    thread.start()
    
    return jsonify({
        "status": "received",
        "message": "Images received and workflow started",
        "job_id": job_uid
    }), 200

@app.route('/receive_print_only', methods=['POST'])
def receive_print_only():
    if 'original_image' not in request.files or 'generated_image' not in request.files:
        return jsonify({"error": "Missing image files"}), 400

    original_file = request.files['original_image']
    generated_file = request.files['generated_image']
    
    timestamp = int(time.time())
    orig_f = secure_filename(original_file.filename)
    gen_f = secure_filename(generated_file.filename)
    
    orig_filename = f"received_{timestamp}_orig_{orig_f}"
    gen_filename = f"received_{timestamp}_gen_{gen_f}"
    
    orig_path = os.path.join(UPLOAD_FOLDER, orig_filename)
    gen_path = os.path.join(UPLOAD_FOLDER, gen_filename)
    
    original_file.save(orig_path)
    generated_file.save(gen_path)
    
    theme = request.form.get('theme', 'cny')
    
    print(f"Files received (Print Only): {orig_filename}, {gen_filename}, Theme: {theme}")
    
    # We create a job entry so it shows up in the gallery, but status is 'completed' (for video) or we just mark it as 'photo_only'
    # Actually, the gallery shows 'pending'/'completed' based on video_filename.
    # To make it show up in the gallery as a static image, we can just add it to JOBS with status 'completed' and no video.
    
    new_job = {
        "id": f"print_{timestamp}_{random.randint(1000,9999)}",
        "status": "completed",
        "original_filename": orig_filename,
        "generated_filename": gen_filename,
        "video_filename": None,
        "timestamp": time.time(),
        "print_only": True
    }
    
    with JOBS_LOCK:
        JOBS.append(new_job)
        _save_jobs_locked()

    # Enqueue for edge print agents (Mode 1 & Mode 2)
    add_to_print_queue(new_job["id"], f"/uploads/{gen_filename}")

    return jsonify({
        "status": "received",
        "message": "Images received for printing",
        "job_id": new_job["id"]
    }), 200

# ============================================================
# PRINT QUEUE FOR EDGE PRINT AGENTS (Modes 1 & 2)
# ============================================================
pending_print_jobs = {}


def add_to_print_queue(job_id, image_url):
    pending_print_jobs[job_id] = {
        'job_id': job_id,
        'image_url': image_url,
        'timestamp': time.time()
    }
    print(f"🖨️ [PrintQueue-5001] Job {job_id} added to edge print queue (Pending: {len(pending_print_jobs)})")


@app.route('/api/print-queue/pending', methods=['GET'])
def get_pending_print_jobs():
    """Retrieve all pending print jobs for connected edge print agents."""
    return jsonify({
        'jobs': list(pending_print_jobs.values()),
        'count': len(pending_print_jobs)
    })


@app.route('/api/print-queue/ack/<job_id>', methods=['POST', 'GET'])
def ack_print_job(job_id):
    """Acknowledge that an edge print agent has printed the job."""
    if job_id in pending_print_jobs:
        del pending_print_jobs[job_id]
        print(f"✅ [PrintQueue-5001] Job {job_id} acknowledged and removed from queue. Remaining: {len(pending_print_jobs)}")
        return jsonify({'status': 'success', 'message': f'Job {job_id} acknowledged'})
    return jsonify({'status': 'not_found', 'message': f'Job {job_id} not in pending queue'}), 404

# --- QR Code & Mobile View Logic ---

@app.route('/mobile/view/<job_id>')
def mobile_view(job_id):
    target_job = None
    with JOBS_LOCK:
        for job in JOBS:
            if job['id'] == job_id:
                target_job = job
                break
    
    if target_job:
        return render_template('mobile_view.html', job=target_job)
    else:
        return "Job not found", 404

@app.route('/api/qr/<job_id>')
def get_qr_code(job_id):
    # 1. Construct the public URL for the mobile view
    mobile_url = f"{PUBLIC_URL}/mobile/view/{job_id}"
    
    # 2. Generate QR Code
    qr = qrcode.QRCode(
        version=1,
        error_correction=qrcode.constants.ERROR_CORRECT_L,
        box_size=10,
        border=4,
    )
    qr.add_data(mobile_url)
    qr.make(fit=True)

    img = qr.make_image(fill_color="black", back_color="white")
    
    # 3. Save to memory buffer
    img_io = io.BytesIO()
    img.save(img_io, 'PNG')
    img_io.seek(0)
    
    return send_file(img_io, mimetype='image/png')

@app.route('/api/print/<job_id>')
def print_image(job_id):
    """Trigger printing for a specific job's generated image"""
    target_job = None
    with JOBS_LOCK:
        for job in JOBS:
            if job['id'] == job_id:
                target_job = job
                break
    
    if not target_job:
        return jsonify({"error": "Job not found"}), 404
        
    gen_filename = target_job.get('generated_filename')
    if not gen_filename:
        return jsonify({"error": "Generated image not found in job"}), 404
        
    image_path = os.path.join(UPLOAD_FOLDER, gen_filename)
    if not os.path.exists(image_path):
        return jsonify({"error": f"Image file not found: {gen_filename}"}), 404

    # 1. Enqueue job for connected edge print agents (Mode 1 & Mode 2)
    image_rel_url = f"/uploads/{gen_filename}"
    add_to_print_queue(job_id, image_rel_url)
        
    def run_print_task(path):
        try:
            current_os = platform.system()
            print(f"🖨️  Initiating local print attempt [{current_os}]: {path}")
            
            if current_os == "Windows":
                os.startfile(path, "print")
                print(f"✅ Windows print verb called for: {path}")
            else:
                # Linux: Try lp first, then lpr as fallback
                # Targeting G500USB specifically
                import shutil
                if shutil.which('lp'):
                    print(f"🔍 Attempting to print to G500USB via lp...")
                    cmd = ['lp', '-d', 'G500USB', path]
                    result = subprocess.run(cmd, capture_output=True, text=True)
                    if result.returncode == 0:
                        print(f"✅ Print job successfully queued: {result.stdout.strip()}")
                        return
                    print(f"⚠️  'lp' failed, trying 'lpr' fallback...")
                    result_lpr = subprocess.run(['lpr', '-P', 'G500USB', path], capture_output=True, text=True)
                    if result_lpr.returncode == 0:
                        print(f"✅ Print job sent via lpr fallback.")
                        return
                    print(f"Notice: Local print commands failed (expected on headless DGX).")
                else:
                    print(f"Notice: Local CUPS lp command not found (expected on headless DGX).")
                
        except Exception as e:
            print(f"Notice: Local print dispatch skipped or failed: {e}")

    # Run in background thread
    thread = threading.Thread(target=run_print_task, args=(image_path,), daemon=True)
    thread.start()
    
    return jsonify({"status": "success", "message": "Print job initiated and queued for edge agents"})

if __name__ == '__main__':
    print_config()
    print(f"🐧 Linux Receiver listening on 0.0.0.0:{LISTEN_PORT}")
    app.run(host='0.0.0.0', port=LISTEN_PORT)
