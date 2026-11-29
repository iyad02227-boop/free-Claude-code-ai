#!/usr/bin/env bash
# ==============================================================================
# Colab AI Gateway — Free Claude Code, Antigravity & Android Studio via Ollama
# ==============================================================================
# Runs Ollama on Google Colab GPU, exposes Anthropic & OpenAI compatible APIs
# through Cloudflare Quick Tunnel, and generates ready-to-use client configs.
# ==============================================================================

set -euo pipefail

# --- Configuration (Override via environment variables if needed) -------------
OLLAMA_PORT="${OLLAMA_PORT:-11434}"
CONTEXT_LENGTH="${OLLAMA_CONTEXT_LENGTH:-16384}"
KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:-24h}"
PRE_SELECTED_MODEL=""
TUNNEL_LOG="/tmp/cloudflared.log"
OLLAMA_LOG="/tmp/ollama.log"
TUNNEL_PID=""

# --- ANSI Colors --------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# --- Logging Helpers ----------------------------------------------------------
log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[OK]${NC}   $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error()   { echo -e "${RED}[ERR]${NC}  $*"; }

print_banner() {
    echo -e "${CYAN}${BOLD}"
    echo "========================================================================"
    echo "   COLAB AI GATEWAY  |  Claude Code • Antigravity • Android Studio      "
    echo "========================================================================"
    echo -e "${NC}"
}

cleanup() {
    echo ""
    log_warn "Shutting down Cloudflare Tunnel..."
    if [[ -n "${TUNNEL_PID}" ]] && kill -0 "${TUNNEL_PID}" 2>/dev/null; then
        kill "${TUNNEL_PID}" 2>/dev/null || true
    fi
    log_info "Session ended. Ollama remains installed on this runtime."
    exit 0
}
trap cleanup INT TERM

# --- Parse CLI Arguments ------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -m|--model)
            PRE_SELECTED_MODEL="${2:-}"
            shift 2
            ;;
        -c|--context)
            CONTEXT_LENGTH="${2:-16384}"
            shift 2
            ;;
        -h|--help)
            echo "Usage: ./start.sh [--model <ollama_model>] [--context <tokens>]"
            echo "Example: ./start.sh --model qwen3:8b --context 16384"
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            exit 1
            ;;
    esac
done

# --- Step 1: Check & Start Ollama ---------------------------------------------
setup_ollama() {
    log_info "Checking Ollama installation..."
    if ! command -v ollama >/dev/null 2>&1; then
        log_warn "Ollama not found. Installing Ollama..."
        curl -fsSL https://ollama.com/install.sh | sh
        log_success "Ollama installed successfully."
    else
        log_success "Ollama found: $(ollama --version 2>/dev/null | head -n 1)"
    fi

    # Restart Ollama with remote-friendly & CORS-enabled env vars for IDEs
    if pgrep -x ollama >/dev/null 2>&1; then
        log_info "Restarting Ollama daemon with GPU, CORS, and context settings..."
        pkill -x ollama || true
        sleep 2
    else
        log_info "Starting Ollama daemon..."
    fi

    export OLLAMA_HOST="0.0.0.0:${OLLAMA_PORT}"
    export OLLAMA_ORIGINS="*"
    export OLLAMA_KEEP_ALIVE="${KEEP_ALIVE}"
    export OLLAMA_CONTEXT_LENGTH="${CONTEXT_LENGTH}"
    unset OLLAMA_FLASH_ATTENTION OLLAMA_KV_CACHE_TYPE || true

    nohup ollama serve > "${OLLAMA_LOG}" 2>&1 &

    # Wait for Ollama API readiness
    local ready=0
    for _ in $(seq 1 25); do
        if curl -sf "http://127.0.0.1:${OLLAMA_PORT}/api/tags" >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 1
    done

    if [[ "${ready}" -ne 1 ]]; then
        log_error "Ollama failed to start. Last log lines:"
        tail -n 20 "${OLLAMA_LOG}" || true
        exit 1
    fi
    log_success "Ollama is running on port ${OLLAMA_PORT} (Context: ${CONTEXT_LENGTH}, CORS: *)."
}

# --- Step 2: Pull New Model Helper --------------------------------------------
pull_model_menu() {
    echo ""
    echo -e "${BOLD}Select a recommended model to download (Tool-Calling Ready):${NC}"
    echo -e "  ${CYAN}1)${NC} qwen3:8b           ${DIM}(~5.2 GB — Fast, great tool-calling for T4 GPU)${NC}"
    echo -e "  ${CYAN}2)${NC} qwen3:14b          ${DIM}(~9.3 GB — Smarter coding & reasoning for T4 GPU)${NC}"
    echo -e "  ${CYAN}3)${NC} qwen2.5-coder:14b  ${DIM}(~9.0 GB — Strong pure code generation)${NC}"
    echo -e "  ${CYAN}4)${NC} qwen2.5-coder:7b   ${DIM}(~4.7 GB — Ultra-fast lightweight coding)${NC}"
    echo -e "  ${CYAN}5)${NC} Custom model name  ${DIM}(Enter any tag from ollama.com/library)${NC}"
    echo ""

    local choice=""
    local target=""
    while true; do
        read -r -p "Choose an option [1-5]: " choice
        case "${choice}" in
            1) target="qwen3:8b"; break ;;
            2) target="qwen3:14b"; break ;;
            3) target="qwen2.5-coder:14b"; break ;;
            4) target="qwen2.5-coder:7b"; break ;;
            5)
                read -r -p "Enter exact Ollama model tag (e.g., devstral:24b): " target
                [[ -n "${target}" ]] && break
                log_warn "Model name cannot be empty."
                ;;
            *) log_warn "Invalid selection. Enter a number between 1 and 5." ;;
        esac
    done

    log_info "Pulling model '${target}'..."
    ollama pull "${target}"
    SELECTED_MODEL="${target}"
    log_success "Model '${SELECTED_MODEL}' downloaded successfully."
}

# --- Step 3: Select Installed or Pull New Model -------------------------------
select_model() {
    if [[ -n "${PRE_SELECTED_MODEL}" ]]; then
        SELECTED_MODEL="${PRE_SELECTED_MODEL}"
        if ! ollama list 2>/dev/null | awk 'NR>1 {print $1}' | grep -Fxq "${SELECTED_MODEL}"; then
            log_warn "Model '${SELECTED_MODEL}' is not installed locally. Pulling now..."
            ollama pull "${SELECTED_MODEL}"
        fi
        log_success "Selected model: ${SELECTED_MODEL}"
        return
    fi

    mapfile -t INSTALLED_MODELS < <(ollama list 2>/dev/null | awk 'NR>1 && NF>0 {print $1}')

    if [[ "${#INSTALLED_MODELS[@]}" -eq 0 ]]; then
        log_warn "No local models installed yet."
        pull_model_menu
        return
    fi

    echo ""
    echo -e "${BOLD}Installed Ollama Models:${NC}"
    local i=1
    for m in "${INSTALLED_MODELS[@]}"; do
        local size
        size=$(ollama list | awk -v mod="$m" '$1 == mod {print $3 " " $4}')
        echo -e "  ${CYAN}${i})${NC} ${m} ${DIM}(${size})${NC}"
        ((i++))
    done
    echo -e "  ${GREEN}${i})${NC} + Download / Pull a new model"
    echo ""

    local selection=""
    while true; do
        read -r -p "Select a model [1-${i}]: " selection
        if [[ "${selection}" =~ ^[0-9]+$ ]]; then
            if (( selection >= 1 && selection < i )); then
                SELECTED_MODEL="${INSTALLED_MODELS[$((selection - 1))]}"
                log_success "Selected model: ${SELECTED_MODEL}"
                break
            elif (( selection == i )); then
                pull_model_menu
                break
            fi
        fi
        log_warn "Please enter a valid number between 1 and ${i}."
    done
}

# --- Step 4: Unload Running Models & Preload Selected Model -------------------
switch_and_verify_gpu() {
    log_info "Unloading any currently running models to free VRAM..."
    mapfile -t RUNNING_MODELS < <(ollama ps 2>/dev/null | awk 'NR>1 && NF>0 {print $1}')
    if [[ "${#RUNNING_MODELS[@]}" -gt 0 ]]; then
        for rm_model in "${RUNNING_MODELS[@]}"; do
            log_info "Stopping: ${rm_model}"
            ollama stop "${rm_model}" >/dev/null 2>&1 || true
        done
    else
        log_info "No active models in memory."
    fi

    log_info "Loading '${SELECTED_MODEL}' into memory (Keep-Alive: ${KEEP_ALIVE})..."
    curl -sf "http://127.0.0.1:${OLLAMA_PORT}/api/generate" \
        -H "Content-Type: application/json" \
        -d "{\"model\":\"${SELECTED_MODEL}\",\"keep_alive\":\"${KEEP_ALIVE}\"}" >/dev/null

    echo ""
    echo -e "${BOLD}--- Hardware & GPU Verification ---${NC}"
    local ps_output
    ps_output=$(ollama ps 2>/dev/null || true)
    echo "${ps_output}"
    echo ""

    if echo "${ps_output}" | grep -q "100% GPU"; then
        log_success "Confirmed: '${SELECTED_MODEL}' is running 100% on GPU."
    elif echo "${ps_output}" | grep -qi "GPU"; then
        log_warn "Partial GPU offload detected! The model is split between GPU and CPU (may be slow)."
    else
        log_error "Model is NOT using GPU! Enable GPU in Colab: Runtime -> Change runtime type -> T4 GPU."
    fi

    if command -v nvidia-smi >/dev/null 2>&1; then
        local gpu_stats
        gpu_stats=$(nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader 2>/dev/null || true)
        if [[ -n "${gpu_stats}" ]]; then
            log_info "NVIDIA GPU: ${gpu_stats}"
        fi
    fi
}

# --- Step 5: Install & Start Cloudflare Tunnel --------------------------------
start_cloudflare_tunnel() {
    echo ""
    log_info "Checking cloudflared..."
    local cf_bin=""
    if command -v cloudflared >/dev/null 2>&1; then
        cf_bin="$(command -v cloudflared)"
    elif [[ -x "./cloudflared" ]]; then
        cf_bin="./cloudflared"
    else
        log_warn "cloudflared not found. Downloading official binary..."
        local install_path="/usr/local/bin/cloudflared"
        [[ "$(id -u)" -ne 0 ]] && install_path="./cloudflared"
        curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" -o "${install_path}"
        chmod +x "${install_path}"
        cf_bin="${install_path}"
        log_success "cloudflared downloaded to ${cf_bin}."
    fi

    rm -f "${TUNNEL_LOG}"
    log_info "Starting Cloudflare Quick Tunnel to http://127.0.0.1:${OLLAMA_PORT}..."
    "${cf_bin}" tunnel --url "http://127.0.0.1:${OLLAMA_PORT}" > "${TUNNEL_LOG}" 2>&1 &
    TUNNEL_PID=$!

    TUNNEL_URL=""
    for _ in $(seq 1 30); do
        if ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
            log_error "cloudflared exited unexpectedly:"
            cat "${TUNNEL_LOG}" || true
            exit 1
        fi
        TUNNEL_URL=$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "${TUNNEL_LOG}" | head -n 1 || true)
        if [[ -n "${TUNNEL_URL}" ]]; then
            break
        fi
        sleep 1
    done

    if [[ -z "${TUNNEL_URL}" ]]; then
        log_error "Timed out waiting for Cloudflare Tunnel URL."
        cat "${TUNNEL_LOG}" || true
        cleanup
    fi

    log_success "Tunnel active: ${TUNNEL_URL}"
}

# --- Step 6: Display Client Setup Commands & App Integrations -----------------
print_connection_guide() {
    echo ""
    echo -e "${GREEN}${BOLD}========================================================================${NC}"
    echo -e "${GREEN}${BOLD}  READY TO CONNECT — COPY THE COMMAND FOR YOUR ENVIRONMENT              ${NC}"
    echo -e "${GREEN}${BOLD}========================================================================${NC}"
    echo ""
    echo -e "${BOLD}Tunnel URL :${NC} ${CYAN}${TUNNEL_URL}${NC}"
    echo -e "${BOLD}Model      :${NC} ${CYAN}${SELECTED_MODEL}${NC}"
    echo -e "${BOLD}API Key    :${NC} ${CYAN}ollama${NC}"
    echo -e "${BOLD}Context    :${NC} ${CYAN}${CONTEXT_LENGTH} tokens${NC}"

    echo ""
    echo -e "${YELLOW}${BOLD}1) Windows PowerShell — Configure & Launch Claude Code (One-Liner):${NC}"
    echo -e "${DIM}(Creates/updates ~/.claude/settings.json safely without BOM & starts claude)${NC}"
    echo ""
    cat <<EOF
\$dir="\$env:USERPROFILE\\.claude"; New-Item -ItemType Directory -Force -Path \$dir | Out-Null; \$cfg=@{model="${SELECTED_MODEL}";env=@{ANTHROPIC_BASE_URL="${TUNNEL_URL}";ANTHROPIC_AUTH_TOKEN="ollama";ANTHROPIC_API_KEY="";CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1";CLAUDE_CODE_ATTRIBUTION_HEADER="0";CLAUDE_CODE_MAX_CONTEXT_TOKENS="${CONTEXT_LENGTH}";ANTHROPIC_DEFAULT_OPUS_MODEL="${SELECTED_MODEL}";ANTHROPIC_DEFAULT_SONNET_MODEL="${SELECTED_MODEL}";ANTHROPIC_DEFAULT_HAIKU_MODEL="${SELECTED_MODEL}"}} | ConvertTo-Json -Depth 4; [IO.File]::WriteAllText("\$dir\\settings.json",\$cfg,(New-Object System.Text.UTF8Encoding \$false)); claude
EOF

    echo ""
    echo -e "${YELLOW}${BOLD}2) macOS / Linux — Launch Claude Code:${NC}"
    echo ""
    cat <<EOF
ANTHROPIC_BASE_URL="${TUNNEL_URL}" ANTHROPIC_AUTH_TOKEN="ollama" ANTHROPIC_API_KEY="" CLAUDE_CODE_ATTRIBUTION_HEADER="0" CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1" claude --model "${SELECTED_MODEL}"
EOF

    echo ""
    echo -e "${YELLOW}${BOLD}3) Connect to Antigravity, Android Studio & Other AI Apps:${NC}"
    echo -e "  ${BOLD}• Claude Code inside Android Studio / Antigravity / VS Code:${NC}"
    echo -e "    Run the PowerShell command above once. Both Android Studio's Claude plugin"
    echo -e "    and Antigravity/VS Code extensions automatically read ${CYAN}~/.claude/settings.json${NC}."
    echo -e "    (Reload/restart the IDE after updating settings.json)."
    echo ""
    echo -e "  ${BOLD}• OpenAI-Compatible Apps (Antigravity Custom Models, Cline, Roo Code, Continue, ProxyAI):${NC}"
    echo -e "    Base URL : ${CYAN}${TUNNEL_URL}/v1${NC}"
    echo -e "    API Key  : ${CYAN}ollama${NC}"
    echo -e "    Model ID : ${CYAN}${SELECTED_MODEL}${NC}"
    echo ""
    echo -e "  ${BOLD}• Anthropic-Compatible Apps:${NC}"
    echo -e "    Base URL : ${CYAN}${TUNNEL_URL}${NC}"
    echo -e "    API Key  : ${CYAN}ollama${NC}"
    echo -e "    Model ID : ${CYAN}${SELECTED_MODEL}${NC}"
    echo ""
    echo -e "  ${BOLD}• Native Ollama Clients (Android Studio Continue / Ollama plugins):${NC}"
    echo -e "    Server   : ${CYAN}${TUNNEL_URL}${NC}"
    echo -e "    Model    : ${CYAN}${SELECTED_MODEL}${NC}"

    echo ""
    echo -e "${YELLOW}${BOLD}4) Quick Connection Test (Optional):${NC}"
    echo -e "  curl -s ${TUNNEL_URL}/v1/models | head -c 300"
    echo ""
    echo -e "${GREEN}${BOLD}========================================================================${NC}"
    echo -e "${DIM}Tunnel is running in foreground. Keep this Colab tab open. Press Ctrl+C to stop.${NC}"
}

# --- Main Execution Flow ------------------------------------------------------
main() {
    print_banner
    setup_ollama
    select_model
    switch_and_verify_gpu
    start_cloudflare_tunnel
    print_connection_guide
    wait "${TUNNEL_PID}"
}

main
