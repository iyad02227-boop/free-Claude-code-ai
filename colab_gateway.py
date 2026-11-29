#!/usr/bin/env python3
"""
==============================================================================
Colab AI Gateway (Python Edition)
Free Claude Code, Antigravity & Android Studio via Ollama + Cloudflare Tunnel
==============================================================================
Features:
  - Pure Python stdlib (zero pip dependencies)
  - Auto Context & Tokenization Engine (--context auto) with GPU VRAM detection
  - Auto-Fallback loop to guarantee 100% GPU offload on Colab T4 / L4 / A100
  - Syncs OLLAMA_CONTEXT_LENGTH, CLAUDE_CODE_MAX_CONTEXT_TOKENS, and
    CLAUDE_CODE_MAX_OUTPUT_TOKENS to fix instant "Context limit reached" errors
  - Curated downloadable model catalog (Gemma 4 E4B/12B, Gemma 3 4B, Qwen 3.5/3)
  - Tool-calling capability verification via Ollama /api/show
==============================================================================
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

# --- ANSI Colors --------------------------------------------------------------
RED = "\033[0;31m"
GREEN = "\033[0;32m"
YELLOW = "\033[1;33m"
BLUE = "\033[0;34m"
CYAN = "\033[0;36m"
MAGENTA = "\033[0;35m"
BOLD = "\033[1m"
DIM = "\033[2m"
NC = "\033[0m"

# --- Curated Downloadable Model Catalog ---------------------------------------
RECOMMENDED_MODELS = [
    {
        "tag": "gemma4:e4b",
        "size": "~6.6 GB",
        "vram": "T4 16GB+",
        "tools": True,
        "desc": "Google Gemma 4 Effective 4B — Vision, Thinking, Tools, 128K ctx",
    },
    {
        "tag": "gemma4:12b",
        "size": "~8.0 GB",
        "vram": "T4 16GB+",
        "tools": True,
        "desc": "Google Gemma 4 12B — Frontier local coding/vision, 256K ctx",
    },
    {
        "tag": "gemma3:4b",
        "size": "~3.3 GB",
        "vram": "8GB+ / T4",
        "tools": False,
        "desc": "Ultra-fast lightweight Gemma 3 4B (Vision, huge context room)",
    },
    {
        "tag": "qwen3.5:9b",
        "size": "~6.6 GB",
        "vram": "T4 16GB+",
        "tools": True,
        "desc": "Top Claude Code agent pick on 16GB GPU (64K ctx + Tools + Thinking)",
    },
    {
        "tag": "qwen3:8b",
        "size": "~5.2 GB",
        "vram": "T4 16GB+",
        "tools": True,
        "desc": "Fast & reliable tool-calling for Claude Code on T4",
    },
    {
        "tag": "qwen3:14b",
        "size": "~9.3 GB",
        "vram": "T4 16GB+",
        "tools": True,
        "desc": "Smarter coding & reasoning (runs great at 32K ctx on T4)",
    },
    {
        "tag": "qwen2.5-coder:14b",
        "size": "~9.0 GB",
        "vram": "T4 16GB+",
        "tools": True,
        "desc": "Strong pure code generation specialist",
    },
    {
        "tag": "qwen2.5-coder:7b",
        "size": "~4.7 GB",
        "vram": "8GB+ / T4",
        "tools": True,
        "desc": "Ultra-fast lightweight coding model with massive context room",
    },
]

TUNNEL_LOG = Path("/tmp/cloudflared.log")
OLLAMA_LOG = Path("/tmp/ollama.log")
TUNNEL_PROC: Optional[subprocess.Popen] = None


# --- Logging Helpers ----------------------------------------------------------
def log_info(msg: str) -> None:
    print(f"{BLUE}[INFO]{NC} {msg}", flush=True)


def log_ok(msg: str) -> None:
    print(f"{GREEN}[OK]{NC}   {msg}", flush=True)


def log_warn(msg: str) -> None:
    print(f"{YELLOW}[WARN]{NC} {msg}", flush=True)


def log_err(msg: str) -> None:
    print(f"{RED}[ERR]{NC}  {msg}", flush=True)


def print_banner() -> None:
    print(f"{CYAN}{BOLD}")
    print("=" * 74)
    print("   COLAB AI GATEWAY (PY) | Claude Code • Antigravity • Android Studio")
    print("=" * 74)
    print(f"{NC}", flush=True)


def cleanup_handler(signum: int = 0, _frame: Any = None) -> None:
    global TUNNEL_PROC
    print("", flush=True)
    log_warn("Shutting down Cloudflare Tunnel...")
    if TUNNEL_PROC and TUNNEL_PROC.poll() is None:
        TUNNEL_PROC.terminate()
        try:
            TUNNEL_PROC.wait(timeout=5)
        except subprocess.TimeoutExpired:
            TUNNEL_PROC.kill()
    log_info("Session ended. Ollama remains installed on this runtime.")
    sys.exit(0)


# --- HTTP / Ollama API Helpers ------------------------------------------------
def api_request(
    port: int,
    endpoint: str,
    payload: Optional[Dict[str, Any]] = None,
    timeout: int = 15,
) -> Dict[str, Any]:
    url = f"http://127.0.0.1:{port}{endpoint}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    req = urllib.request.Request(url, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8")
        return json.loads(raw) if raw.strip() else {}


def format_bytes_gb(num_bytes: int) -> str:
    return f"{num_bytes / (1024 ** 3):.2f} GB"


# --- Hardware Detection -------------------------------------------------------
def detect_gpu() -> Optional[Dict[str, Any]]:
    if not shutil.which("nvidia-smi"):
        return None
    try:
        out = subprocess.check_output(
            [
                "nvidia-smi",
                "--query-gpu=name,memory.total,memory.free,compute_cap",
                "--format=csv,noheader,nounits",
            ],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
        if not out:
            return None
        first_line = out.splitlines()[0]
        parts = [p.strip() for p in first_line.split(",")]
        return {
            "name": parts[0],
            "total_mb": int(float(parts[1])),
            "free_mb": int(float(parts[2])),
            "compute_cap": float(parts[3]) if len(parts) > 3 else 0.0,
        }
    except Exception:
        return None


# --- Step 1: Install & Start Ollama -------------------------------------------
def ensure_ollama_installed() -> None:
    log_info("Checking Ollama installation...")
    if not shutil.which("ollama"):
        log_warn("Ollama not found. Installing Ollama...")
        subprocess.run(
            "curl -fsSL https://ollama.com/install.sh | sh",
            shell=True,
            check=True,
        )
        log_ok("Ollama installed successfully.")
    else:
        ver = subprocess.run(
            ["ollama", "--version"],
            capture_output=True,
            text=True,
            check=False,
        )
        version_str = (ver.stdout or ver.stderr).strip().splitlines()[0]
        log_ok(f"Ollama found: {version_str}")


def start_ollama_daemon(
    port: int,
    context_length: int,
    keep_alive: str,
    flash_attn: bool = False,
    kv_cache: Optional[str] = None,
) -> None:
    subprocess.run(["pkill", "-x", "ollama"], stderr=subprocess.DEVNULL, check=False)
    time.sleep(1.5)

    env = os.environ.copy()
    env["OLLAMA_HOST"] = f"0.0.0.0:{port}"
    env["OLLAMA_ORIGINS"] = "*"
    env["OLLAMA_KEEP_ALIVE"] = keep_alive
    env["OLLAMA_CONTEXT_LENGTH"] = str(context_length)

    if flash_attn:
        env["OLLAMA_FLASH_ATTENTION"] = "1"
        if kv_cache and kv_cache != "f16":
            env["OLLAMA_KV_CACHE_TYPE"] = kv_cache
        else:
            env.pop("OLLAMA_KV_CACHE_TYPE", None)
    else:
        env.pop("OLLAMA_FLASH_ATTENTION", None)
        env.pop("OLLAMA_KV_CACHE_TYPE", None)

    kv_label = f"FlashAttn+KV:{kv_cache}" if (flash_attn and kv_cache) else "Standard FP16 KV"
    log_info(
        f"Starting Ollama on port {port} "
        f"(Context: {context_length}, {kv_label}, CORS: *)..."
    )

    log_file = open(OLLAMA_LOG, "w", encoding="utf-8")
    subprocess.Popen(
        ["ollama", "serve"],
        env=env,
        stdout=log_file,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )

    for _ in range(30):
        try:
            api_request(port, "/api/tags", timeout=2)
            log_ok("Ollama API is ready.")
            return
        except Exception:
            time.sleep(1)

    log_err("Ollama failed to start. Last 20 log lines:")
    if OLLAMA_LOG.exists():
        lines = OLLAMA_LOG.read_text(errors="ignore").splitlines()[-20:]
        print("\n".join(lines), flush=True)
    sys.exit(1)


# --- Step 2 & 3: Model Catalog & Interactive Selection ------------------------
def get_installed_models(port: int) -> List[Dict[str, Any]]:
    try:
        data = api_request(port, "/api/tags", timeout=5)
        return data.get("models", [])
    except Exception:
        return []


def pull_model(tag: str) -> None:
    log_info(f"Pulling model '{tag}' from Ollama library...")
    subprocess.run(["ollama", "pull", tag], check=True)
    log_ok(f"Model '{tag}' downloaded successfully.")


def show_download_catalog() -> str:
    print(f"\n{BOLD}Recommended Models to Download (Optimized for Colab GPU):{NC}")
    print(f"{DIM}{'No.':<4} {'Model Tag':<20} {'Size':<9} {'Tools':<7} {'Notes'}{NC}")
    print(f"{DIM}{'-' * 78}{NC}")
    for idx, m in enumerate(RECOMMENDED_MODELS, start=1):
        tools_badge = f"{GREEN}Yes{NC}" if m["tools"] else f"{YELLOW}Chat{NC}"
        print(
            f"  {CYAN}{idx}){NC} {BOLD}{m['tag']:<19}{NC} {m['size']:<9} "
            f"{tools_badge:<16} {DIM}{m['desc']}{NC}"
        )
    custom_idx = len(RECOMMENDED_MODELS) + 1
    print(
        f"  {MAGENTA}{custom_idx}){NC} {BOLD}Custom model tag{NC}    "
        f"{DIM}(Enter any tag from ollama.com/library, e.g., gemma4:e2b){NC}\n",
        flush=True,
    )

    while True:
        choice = input(f"Choose a model to download [1-{custom_idx}]: ").strip()
        if choice.isdigit():
            num = int(choice)
            if 1 <= num <= len(RECOMMENDED_MODELS):
                target = RECOMMENDED_MODELS[num - 1]["tag"]
                pull_model(target)
                return target
            if num == custom_idx:
                custom = input("Enter exact Ollama model tag (e.g., gemma4:e4b): ").strip()
                if custom:
                    pull_model(custom)
                    return custom
                log_warn("Model tag cannot be empty.")
                continue
        log_warn(f"Invalid selection. Enter a number between 1 and {custom_idx}.")


def select_model(port: int, pre_selected: Optional[str]) -> str:
    installed = get_installed_models(port)
    installed_names = [m["name"] for m in installed]

    if pre_selected:
        if pre_selected not in installed_names and f"{pre_selected}:latest" not in installed_names:
            log_warn(f"Model '{pre_selected}' is not installed locally.")
            pull_model(pre_selected)
        log_ok(f"Selected model: {pre_selected}")
        return pre_selected

    if not installed:
        log_warn("No local models installed yet.")
        return show_download_catalog()

    print(f"\n{BOLD}Installed Ollama Models:{NC}")
    for idx, m in enumerate(installed, start=1):
        size_str = format_bytes_gb(m.get("size", 0))
        quant = m.get("details", {}).get("quantization_level", "")
        meta = f"{size_str}" + (f", {quant}" if quant else "")
        print(f"  {CYAN}{idx}){NC} {BOLD}{m['name']}{NC} {DIM}({meta}){NC}")

    dl_idx = len(installed) + 1
    print(f"  {GREEN}{dl_idx}){NC} + Browse & Download a new model (Gemma 4, Qwen 3.5, etc.)\n", flush=True)

    while True:
        choice = input(f"Select a model [1-{dl_idx}]: ").strip()
        if choice.isdigit():
            num = int(choice)
            if 1 <= num < dl_idx:
                selected = installed[num - 1]["name"]
                log_ok(f"Selected model: {selected}")
                return selected
            if num == dl_idx:
                return show_download_catalog()
        log_warn(f"Please enter a number between 1 and {dl_idx}.")


# --- Step 4: Model Inspection & Auto Context / Tokenization Engine ------------
def inspect_model(port: int, model: str) -> Dict[str, Any]:
    size_bytes = 0
    for m in get_installed_models(port):
        if m["name"] == model or m["name"] == f"{model}:latest":
            size_bytes = m.get("size", 0)
            break

    capabilities: List[str] = []
    native_ctx = 131072
    try:
        info = api_request(port, "/api/show", {"model": model}, timeout=10)
        capabilities = info.get("capabilities", [])
        model_info = info.get("model_info", {})
        for k, v in model_info.items():
            if k.endswith(".context_length") and isinstance(v, int):
                native_ctx = v
                break
    except Exception:
        pass

    return {
        "size_gb": size_bytes / (1024 ** 3) if size_bytes else 5.5,
        "capabilities": capabilities,
        "native_ctx": native_ctx,
    }


def build_context_candidates(
    gpu: Optional[Dict[str, Any]],
    model_size_gb: float,
    native_ctx: int,
    requested_ctx: str,
    requested_kv: str,
) -> List[Tuple[int, bool, Optional[str]]]:
    """
    Returns ordered list of (context_length, flash_attn, kv_cache_type) to try.
    Solves Claude Code's 20K system-prompt floor & 200K/4K mismatch automatically.
    """
    compute_cap = gpu["compute_cap"] if gpu else 0.0
    total_gb = (gpu["total_mb"] / 1024.0) if gpu else 0.0

    # Decide Flash Attention + KV Cache quantization
    if requested_kv == "auto":
        use_flash = compute_cap >= 7.5  # T4 (7.5), L4 (8.9), A100 (8.0)
        kv_type = "q8_0" if use_flash else None
    elif requested_kv in ("q8_0", "q4_0"):
        use_flash = True
        kv_type = requested_kv
    else:
        use_flash = False
        kv_type = None

    if requested_ctx.lower() != "auto":
        explicit_ctx = min(int(requested_ctx), native_ctx)
        return [(explicit_ctx, use_flash, kv_type)]

    # Auto context sizing based on VRAM headroom
    headroom_gb = total_gb - model_size_gb - 1.5
    if total_gb >= 22.0:  # L4 / A100
        raw_ladder = [65536, 49152, 32768]
    elif total_gb >= 14.0:  # Colab T4 (~15 GB)
        if headroom_gb >= 6.0:
            raw_ladder = [65536, 49152, 32768, 24576]
        elif headroom_gb >= 3.2:
            raw_ladder = [32768, 24576, 16384]
        else:
            raw_ladder = [24576, 16384]
    else:
        raw_ladder = [32768, 16384]

    # Clamp to native model context & deduplicate
    clamped = []
    for c in raw_ladder:
        val = min(c, native_ctx)
        if val not in clamped:
            clamped.append(val)

    candidates: List[Tuple[int, bool, Optional[str]]] = [
        (c, use_flash, kv_type) for c in clamped
    ]
    # Add safe non-flash fallback in case a specific model/driver rejects FlashAttn
    if use_flash:
        safe_ctx = min(32768, native_ctx)
        candidates.append((safe_ctx, False, None))
    return candidates


def compute_safe_max_output_tokens(context_length: int) -> int:
    """Prevents Claude Code's 'exceeded output token maximum' error."""
    if context_length >= 65536:
        return 16384
    if context_length >= 24576:
        return 8192
    return 4096


def unload_all_models(port: int) -> None:
    try:
        ps = api_request(port, "/api/ps", timeout=5)
        for m in ps.get("models", []):
            name = m.get("name")
            if name:
                log_info(f"Unloading active model: {name}")
                subprocess.run(
                    ["ollama", "stop", name],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
    except Exception:
        pass


def configure_and_verify_gpu(
    port: int,
    model: str,
    keep_alive: str,
    requested_ctx: str,
    requested_kv: str,
    gpu: Optional[Dict[str, Any]],
) -> Tuple[int, Dict[str, Any]]:
    meta = inspect_model(port, model)
    caps = meta["capabilities"]

    print(f"\n{BOLD}--- Auto-Tokenization & Hardware Plan ---{NC}")
    if gpu:
        log_info(
            f"GPU Detected: {gpu['name']} "
            f"({gpu['total_mb'] / 1024:.1f} GB VRAM, Compute {gpu['compute_cap']})"
        )
    else:
        log_warn("No NVIDIA GPU detected! Enable T4 GPU in Colab Runtime settings.")

    log_info(
        f"Model Size: {meta['size_gb']:.2f} GB | Native Max Context: {meta['native_ctx']:,} tokens"
    )
    if caps:
        log_info(f"Capabilities: {', '.join(caps)}")
        if "tools" not in caps:
            log_warn(
                f"'{model}' does NOT advertise 'tools' capability! "
                "Claude Code / Antigravity agent edits require tool-calling models "
                "(e.g., gemma4:e4b, qwen3.5:9b, qwen3:8b)."
            )

    candidates = build_context_candidates(
        gpu=gpu,
        model_size_gb=meta["size_gb"],
        native_ctx=meta["native_ctx"],
        requested_ctx=requested_ctx,
        requested_kv=requested_kv,
    )

    is_auto = requested_ctx.lower() == "auto"
    final_ctx = candidates[-1][0]

    for idx, (ctx, flash_attn, kv_cache) in enumerate(candidates):
        start_ollama_daemon(
            port=port,
            context_length=ctx,
            keep_alive=keep_alive,
            flash_attn=flash_attn,
            kv_cache=kv_cache,
        )
        unload_all_models(port)

        log_info(f"Preloading '{model}' with {ctx:,} token context...")
        try:
            api_request(
                port,
                "/api/generate",
                {
                    "model": model,
                    "prompt": "",
                    "keep_alive": keep_alive,
                    "options": {"num_ctx": ctx},
                },
                timeout=120,
            )
        except Exception as exc:
            log_warn(f"Failed to load at {ctx:,} tokens ({exc}).")
            if idx + 1 < len(candidates):
                log_info("Auto-fallback: trying safer context/KV configuration...")
                continue
            log_err("Could not load model into memory.")
            sys.exit(1)

        # Verify via /api/ps
        ps_data = api_request(port, "/api/ps", timeout=5)
        running = ps_data.get("models", [])
        if not running:
            log_warn("Model did not stay resident in memory.")
            continue

        m_ps = running[0]
        total_size = m_ps.get("size", 1)
        vram_size = m_ps.get("size_vram", 0)
        gpu_pct = (vram_size / total_size) * 100.0 if total_size else 0.0
        actual_ctx = m_ps.get("context_length", ctx)

        print(f"\n{BOLD}--- GPU Verification ---{NC}")
        subprocess.run(["ollama", "ps"], check=False)

        if not gpu or gpu_pct >= 99.5:
            if gpu:
                log_ok(
                    f"Confirmed: '{model}' is 100% on GPU "
                    f"({format_bytes_gb(vram_size)} VRAM, Context: {actual_ctx:,} tokens)."
                )
            final_ctx = actual_ctx
            break
        elif is_auto and idx + 1 < len(candidates):
            log_warn(
                f"Partial GPU offload ({gpu_pct:.0f}% GPU) at {ctx:,} tokens! "
                "Stepping down context automatically for 100% GPU speed..."
            )
            continue
        else:
            log_warn(
                f"Running with partial GPU offload ({gpu_pct:.0f}% GPU). "
                "Consider a smaller model or lower --context."
            )
            final_ctx = actual_ctx
            break

    if final_ctx < 32768:
        log_warn(
            f"Verified context ({final_ctx:,}) is below 32,768 tokens. "
            "Claude Code's system prompt uses ~20K tokens — use /compact frequently "
            "or choose a lighter model (e.g., gemma4:e4b or qwen3:8b) for 64K."
        )

    return final_ctx, meta


# --- Step 5: Cloudflare Quick Tunnel ------------------------------------------
def ensure_cloudflared() -> str:
    existing = shutil.which("cloudflared")
    if existing:
        return existing
    local_bin = Path("./cloudflared")
    if local_bin.exists() and os.access(local_bin, os.X_OK):
        return str(local_bin)

    log_warn("cloudflared not found. Downloading official Linux amd64 binary...")
    install_path = Path("/usr/local/bin/cloudflared") if os.geteuid() == 0 else local_bin
    url = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
    urllib.request.urlretrieve(url, str(install_path))
    install_path.chmod(0o755)
    log_ok(f"cloudflared installed to {install_path}")
    return str(install_path)


def start_cloudflare_tunnel(port: int) -> str:
    global TUNNEL_PROC
    print("", flush=True)
    cf_bin = ensure_cloudflared()

    if TUNNEL_LOG.exists():
        TUNNEL_LOG.unlink()

    log_info(f"Starting Cloudflare Quick Tunnel to http://127.0.0.1:{port}...")
    log_fh = open(TUNNEL_LOG, "w", encoding="utf-8")
    TUNNEL_PROC = subprocess.Popen(
        [cf_bin, "tunnel", "--url", f"http://127.0.0.1:{port}"],
        stdout=log_fh,
        stderr=subprocess.STDOUT,
    )

    pattern = re.compile(r"https://[a-zA-Z0-9-]+\.trycloudflare\.com")
    for _ in range(35):
        if TUNNEL_PROC.poll() is not None:
            log_err("cloudflared exited unexpectedly:")
            print(TUNNEL_LOG.read_text(errors="ignore"), flush=True)
            sys.exit(1)
        if TUNNEL_LOG.exists():
            content = TUNNEL_LOG.read_text(errors="ignore")
            match = pattern.search(content)
            if match:
                url = match.group(0)
                log_ok(f"Tunnel active: {url}")
                return url
        time.sleep(1)

    log_err("Timed out waiting for Cloudflare Tunnel URL.")
    print(TUNNEL_LOG.read_text(errors="ignore"), flush=True)
    cleanup_handler()
    return ""


# --- Step 6: Ready-to-Use Connection Guide ------------------------------------
def print_connection_guide(
    tunnel_url: str,
    model: str,
    context_length: int,
    max_output_tokens: int,
) -> None:
    print(f"\n{GREEN}{BOLD}{'=' * 74}{NC}")
    print(f"{GREEN}{BOLD}  READY TO CONNECT — CONTEXT & TOKEN LIMITS AUTO-SYNCED{NC}")
    print(f"{GREEN}{BOLD}{'=' * 74}{NC}\n")

    print(f"{BOLD}Tunnel URL        :{NC} {CYAN}{tunnel_url}{NC}")
    print(f"{BOLD}Model             :{NC} {CYAN}{model}{NC}")
    print(f"{BOLD}API Key           :{NC} {CYAN}ollama{NC}")
    print(f"{BOLD}Verified Context  :{NC} {CYAN}{context_length:,} tokens{NC} (Synced: Ollama ↔ Claude Code)")
    print(f"{BOLD}Max Output Tokens :{NC} {CYAN}{max_output_tokens:,} tokens{NC}")

    # PowerShell one-liner (UTF-8 without BOM)
    ps_cmd = (
        f'$dir="$env:USERPROFILE\\.claude"; '
        f'New-Item -ItemType Directory -Force -Path $dir | Out-Null; '
        f'$cfg=@{{model="{model}";env=@{{'
        f'ANTHROPIC_BASE_URL="{tunnel_url}";'
        f'ANTHROPIC_AUTH_TOKEN="ollama";'
        f'ANTHROPIC_API_KEY="";'
        f'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1";'
        f'CLAUDE_CODE_ATTRIBUTION_HEADER="0";'
        f'CLAUDE_CODE_MAX_CONTEXT_TOKENS="{context_length}";'
        f'CLAUDE_CODE_MAX_OUTPUT_TOKENS="{max_output_tokens}";'
        f'ANTHROPIC_DEFAULT_OPUS_MODEL="{model}";'
        f'ANTHROPIC_DEFAULT_SONNET_MODEL="{model}";'
        f'ANTHROPIC_DEFAULT_HAIKU_MODEL="{model}"'
        f'}}}} | ConvertTo-Json -Depth 4; '
        f'[IO.File]::WriteAllText("$dir\\settings.json",$cfg,(New-Object System.Text.UTF8Encoding $false)); '
        f'claude'
    )

    unix_cmd = (
        f'ANTHROPIC_BASE_URL="{tunnel_url}" '
        f'ANTHROPIC_AUTH_TOKEN="ollama" '
        f'ANTHROPIC_API_KEY="" '
        f'CLAUDE_CODE_ATTRIBUTION_HEADER="0" '
        f'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1" '
        f'CLAUDE_CODE_MAX_CONTEXT_TOKENS="{context_length}" '
        f'CLAUDE_CODE_MAX_OUTPUT_TOKENS="{max_output_tokens}" '
        f'claude --model "{model}"'
    )

    print(f"\n{YELLOW}{BOLD}1) Windows PowerShell — Configure & Launch Claude Code (One-Liner):{NC}")
    print(f"{DIM}(Safely writes ~/.claude/settings.json without BOM & starts claude){NC}\n")
    print(ps_cmd)

    print(f"\n{YELLOW}{BOLD}2) macOS / Linux — Launch Claude Code:{NC}\n")
    print(unix_cmd)

    print(f"\n{YELLOW}{BOLD}3) Antigravity, Android Studio & Other AI Apps:{NC}")
    print(f"  {BOLD}• Claude Code plugin (Android Studio / Antigravity / VS Code):{NC}")
    print(f"    Run the PowerShell command once, then reload your IDE.")
    print(f"    Extensions automatically read {CYAN}~/.claude/settings.json{NC}.\n")

    print(f"  {BOLD}• OpenAI-Compatible (Antigravity Custom, Cline, Roo Code, Continue):{NC}")
    print(f"    Base URL : {CYAN}{tunnel_url}/v1{NC}")
    print(f"    API Key  : {CYAN}ollama{NC}")
    print(f"    Model ID : {CYAN}{model}{NC}\n")

    print(f"  {BOLD}• Anthropic-Compatible Apps:{NC}")
    print(f"    Base URL : {CYAN}{tunnel_url}{NC}")
    print(f"    API Key  : {CYAN}ollama{NC}")
    print(f"    Model ID : {CYAN}{model}{NC}\n")

    print(f"  {BOLD}• Native Ollama Clients:{NC}")
    print(f"    Server   : {CYAN}{tunnel_url}{NC}")
    print(f"    Model    : {CYAN}{model}{NC}")

    print(f"\n{YELLOW}{BOLD}4) Quick Connection Test:{NC}")
    print(f"  curl -s {tunnel_url}/v1/models | head -c 300\n")
    print(f"{GREEN}{BOLD}{'=' * 74}{NC}")
    print(f"{DIM}Tunnel is active. Keep this Colab tab open. Press Ctrl+C to stop.{NC}", flush=True)


# --- CLI & Main ---------------------------------------------------------------
def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Colab AI Gateway — Ollama + Cloudflare Tunnel with Auto Context Sizing"
    )
    parser.add_argument("-m", "--model", default=None, help="Pre-select Ollama model tag (e.g., gemma4:e4b)")
    parser.add_argument(
        "-c",
        "--context",
        default="auto",
        help="Context tokens: 'auto' (default) or explicit integer (e.g., 32768, 65536)",
    )
    parser.add_argument(
        "--kv-cache",
        default="auto",
        choices=["auto", "q8_0", "q4_0", "f16"],
        help="KV cache quantization for longer context on GPU (default: auto)",
    )
    parser.add_argument("--port", type=int, default=int(os.getenv("OLLAMA_PORT", "11434")))
    parser.add_argument("--keep-alive", default=os.getenv("OLLAMA_KEEP_ALIVE", "24h"))
    return parser.parse_args()


def main() -> None:
    signal.signal(signal.SIGINT, cleanup_handler)
    signal.signal(signal.SIGTERM, cleanup_handler)

    args = parse_args()
    print_banner()

    gpu = detect_gpu()
    ensure_ollama_installed()

    # Bootstrap Ollama temporarily to list/pull/inspect models cleanly
    start_ollama_daemon(port=args.port, context_length=32768, keep_alive=args.keep_alive)
    selected_model = select_model(port=args.port, pre_selected=args.model)

    # Apply auto context/KV optimization and verify 100% GPU offload
    verified_ctx, _meta = configure_and_verify_gpu(
        port=args.port,
        model=selected_model,
        keep_alive=args.keep_alive,
        requested_ctx=args.context,
        requested_kv=args.kv_cache,
        gpu=gpu,
    )
    max_output = compute_safe_max_output_tokens(verified_ctx)

    tunnel_url = start_cloudflare_tunnel(port=args.port)
    print_connection_guide(
        tunnel_url=tunnel_url,
        model=selected_model,
        context_length=verified_ctx,
        max_output_tokens=max_output,
    )

    # Keep running until interrupted
    if TUNNEL_PROC:
        TUNNEL_PROC.wait()


if __name__ == "__main__":
    main()
