#!/usr/bin/env bash
# ==============================================================================
# Colab & Local AI Gateway — Smart GPU Runner for Claude Code & IDEs
# ==============================================================================
# Auto-installs dependencies (Ollama, Node.js 18+, clayd), profiles GPU/RAM/CPU,
# runs Ollama 100% on GPU, translates & spoofs Anthropic Claude APIs cleanly
# (zero "non-Anthropic" model errors), exposes via clayd tunnel, and outputs
# ready-to-run Windows or Linux setup commands.
# ==============================================================================

set -euo pipefail

# --- Configuration ------------------------------------------------------------
GATEWAY_PORT="${GATEWAY_PORT:-11434}"
OLLAMA_INTERNAL_PORT="${OLLAMA_INTERNAL_PORT:-11435}"
KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:-24h}"
AUTO_MODE=0

# clayd Tunnel Configuration
CLAYD_RELAY="${CLAYD_RELAY:-https://clayd-rust.vercel.app}"
CLAYD_DOWNLOAD_URL="https://clayd-rust.vercel.app/downloads/clayd-linux-x64-1.0.0.tar.gz"
CLAYD_API_KEY="${CLAYD_API_KEY:-clayd_eyJ2IjoxLCJ1IjoiaXlhZCIsImUiOiJpeWFkMDIyMjdAZ21haWwuY29tIiwicCI6Indnc1pqUUhCREszRDNDZWVTWlllYVEiLCJpYXQiOjE3OTYwNTQxMTc3MTB9.Qiv_cANtPCdbHMINu6v8NokPlmHShUyMyF6c0dbj0lU}"
CLAYD_NAME="${CLAYD_NAME:-}"
CLAYD_NAME_FILE="${HOME}/.clayd_gateway_name"
export PATH="${HOME}/.local/bin:${PATH}"

SELECTED_MODEL=""
CONTEXT_LENGTH="16384"
PLATFORM_CHOICE=""

TUNNEL_LOG="/tmp/clayd.log"
OLLAMA_LOG="/tmp/ollama.log"
PROXY_LOG="/tmp/claude_gateway_proxy.log"
PROXY_SCRIPT="/tmp/claude_ollama_gateway.py"

TUNNEL_PID=""
PROXY_PID=""
TUNNEL_URL=""
TUNNEL_BASE_URL=""
CLEANUP_DONE=0

# Hardware globals
GPU_COUNT=0
GPU_NAME="None"
GPU_VRAM_TOTAL_MB=0
GPU_VRAM_FREE_MB=0
RAM_TOTAL_GB="0"
RAM_AVAIL_GB="0"
CPU_CORES=1
CPU_MODEL="Unknown"

# Anthropic spoofed model IDs (prevents all "model is not from Anthropic" errors)
CLAUDE_SONNET_ALIAS="claude-sonnet-4-6"
CLAUDE_OPUS_ALIAS="claude-opus-4-6"
CLAUDE_HAIKU_ALIAS="claude-haiku-4-5-20251001"

# --- ANSI Colors --------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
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
    echo "   SMART AI GATEWAY  |  Claude Code • Antigravity • Android Studio      "
    echo "========================================================================"
    echo -e "${NC}"
}

cleanup() {
    local exit_code=$?
    if (( CLEANUP_DONE == 1 )); then
        return
    fi
    CLEANUP_DONE=1
    trap - EXIT INT TERM

    if [[ -n "${TUNNEL_PID}" ]] && kill -0 "${TUNNEL_PID}" 2>/dev/null; then
        echo ""
        log_warn "Stopping clayd tunnel gracefully (SIGINT)..."
        kill -INT "${TUNNEL_PID}" 2>/dev/null || true
        for _ in $(seq 1 20); do
            kill -0 "${TUNNEL_PID}" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "${TUNNEL_PID}" 2>/dev/null; then
            kill -KILL -- "-${TUNNEL_PID}" 2>/dev/null || kill -KILL "${TUNNEL_PID}" 2>/dev/null || true
        fi
    fi

    if [[ -n "${PROXY_PID}" ]] && kill -0 "${PROXY_PID}" 2>/dev/null; then
        kill -TERM "${PROXY_PID}" 2>/dev/null || true
    fi

    exit "${exit_code}"
}
trap cleanup EXIT
trap 'exit 0' INT TERM

# --- Parse Minimal CLI Arguments (Interactive by default, or --auto) ----------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto)
            AUTO_MODE=1
            shift
            ;;
        -h|--help)
            echo "Usage:"
            echo "  $0          Run interactively (asks model, context, and platform)"
            echo "  $0 --auto   Auto-select fastest GPU-optimal model & context from hardware"
            exit 0
            ;;
        *)
            log_error "Unknown option '$1'. Run without flags for interactive setup, or use '--auto'."
            exit 1
            ;;
    esac
done

# --- Validate PORT & clayd NAME early -----------------------------------------
is_reserved_clayd_name() {
    case "$1" in
        control|health|admin|api|app|signup|login|download|list|stop) return 0 ;;
        *) return 1 ;;
    esac
}

validate_clayd_name() {
    local name="$1"
    if [[ ! "${name}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        return 1
    fi
    if is_reserved_clayd_name "${name}"; then
        return 1
    fi
    return 0
}

validate_port_and_name() {
    if [[ ! "${GATEWAY_PORT}" =~ ^[0-9]+$ ]] || (( GATEWAY_PORT < 1 || GATEWAY_PORT > 65535 )); then
        log_error "Invalid GATEWAY_PORT '${GATEWAY_PORT}'. Must be an integer 1..65535."
        exit 1
    fi
    if [[ ! "${OLLAMA_INTERNAL_PORT}" =~ ^[0-9]+$ ]] || (( OLLAMA_INTERNAL_PORT < 1 || OLLAMA_INTERNAL_PORT > 65535 )) || (( OLLAMA_INTERNAL_PORT == GATEWAY_PORT )); then
        log_error "Invalid OLLAMA_INTERNAL_PORT '${OLLAMA_INTERNAL_PORT}'."
        exit 1
    fi
    if [[ -z "${CLAYD_API_KEY}" ]]; then
        log_error "CLAYD_API_KEY is empty. A valid clayd API key is required."
        exit 1
    fi

    if [[ -n "${CLAYD_NAME}" ]]; then
        CLAYD_NAME="$(echo "${CLAYD_NAME}" | tr '[:upper:]' '[:lower:]')"
        if ! validate_clayd_name "${CLAYD_NAME}"; then
            log_error "Invalid or reserved clayd name '${CLAYD_NAME}'."
            log_error "Allowed: 1-63 lowercase [a-z0-9-], start/end alnum, not reserved (control,health,admin,api,app,signup,login,download,list,stop)."
            exit 1
        fi
    else
        if [[ -s "${CLAYD_NAME_FILE}" ]]; then
            local saved
            saved="$(tr '[:upper:]' '[:lower:]' < "${CLAYD_NAME_FILE}" | tr -d '[:space:]')"
            if validate_clayd_name "${saved}"; then
                CLAYD_NAME="${saved}"
            fi
        fi
        if [[ -z "${CLAYD_NAME}" ]]; then
            local seed suffix
            seed="$(cat /etc/machine-id 2>/dev/null || hostname 2>/dev/null || echo "colab")-$(id -un 2>/dev/null || echo "user")"
            suffix="$(printf '%s' "${seed}" | sha256sum 2>/dev/null | cut -c1-8 || printf '%s' "${seed}" | cksum | awk '{print $1}')"
            CLAYD_NAME="ai-${suffix}"
            CLAYD_NAME="$(echo "${CLAYD_NAME}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]//g; s/^-*//; s/-*$//')"
            if ! validate_clayd_name "${CLAYD_NAME}"; then
                log_error "Failed to derive a valid clayd tunnel name."
                exit 1
            fi
            printf '%s\n' "${CLAYD_NAME}" > "${CLAYD_NAME_FILE}" 2>/dev/null || true
        fi
    fi

    log_success "Validated port (${GATEWAY_PORT}) and clayd tunnel name ('${CLAYD_NAME}')."
}

# --- Helper: Run with sudo if needed ------------------------------------------
run_priv() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        "$@"
    fi
}

# --- Step 1: Auto-Install Required Tools (No User Prompts) --------------------
install_pkg_if_missing() {
    local cmd="$1"
    local pkg="${2:-$1}"
    if command -v "${cmd}" >/dev/null 2>&1; then
        return 0
    fi
    log_warn "'${cmd}' not found. Installing '${pkg}' automatically..."
    if command -v apt-get >/dev/null 2>&1; then
        run_priv apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive run_priv apt-get install -y -qq "${pkg}" >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        run_priv dnf install -y -q "${pkg}" >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        run_priv yum install -y -q "${pkg}" >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
        run_priv pacman -Sy --noconfirm "${pkg}" >/dev/null 2>&1
    else
        log_error "Cannot auto-install '${pkg}' (no supported package manager found)."
        exit 1
    fi
}

ensure_nodejs_18() {
    local need_node=1
    if command -v node >/dev/null 2>&1; then
        local node_major
        node_major="$(node -v 2>/dev/null | sed 's/^v//' | cut -d. -f1 || echo 0)"
        if [[ "${node_major}" =~ ^[0-9]+$ ]] && (( node_major >= 18 )); then
            need_node=0
            log_success "Node.js found: $(node -v)"
        else
            log_warn "Node.js $(node -v 2>/dev/null || echo 'old') is < 18. Upgrading to Node.js 20..."
        fi
    else
        log_warn "Node.js 18+ not found (required by clayd). Installing Node.js 20..."
    fi

    if (( need_node == 1 )); then
        if command -v apt-get >/dev/null 2>&1; then
            curl -fsSL https://deb.nodesource.com/setup_20.x | run_priv bash - >/dev/null 2>&1
            DEBIAN_FRONTEND=noninteractive run_priv apt-get install -y -qq nodejs >/dev/null 2>&1
        else
            local arch node_arch="x64"
            arch="$(uname -m)"
            [[ "${arch}" == "aarch64" || "${arch}" == "arm64" ]] && node_arch="arm64"
            local node_ver="v20.18.1"
            curl -fsSL "https://nodejs.org/dist/${node_ver}/node-${node_ver}-linux-${node_arch}.tar.xz" -o /tmp/node.tar.xz
            run_priv tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1
            rm -f /tmp/node.tar.xz
        fi
        if ! command -v node >/dev/null 2>&1; then
            log_error "Failed to install Node.js 18+."
            exit 1
        fi
        log_success "Node.js installed: $(node -v)"
    fi
}

install_clayd() {
    if command -v clayd >/dev/null 2>&1; then
        log_success "clayd found: $(command -v clayd)"
        return 0
    fi

    log_warn "clayd not found. Downloading & installing from ${CLAYD_DOWNLOAD_URL}..."
    local install_root="${HOME}/.local/share/clayd"
    local tmp_tgz="/tmp/clayd-linux-x64.tar.gz"
    rm -rf "${install_root}" "${tmp_tgz}"
    mkdir -p "${install_root}"

    # Remove dangling symlink if a previous temp install left one behind
    if [[ -L "${HOME}/.local/bin/clayd" && ! -e "${HOME}/.local/bin/clayd" ]]; then
        rm -f "${HOME}/.local/bin/clayd"
    fi

    curl -fsSL "${CLAYD_DOWNLOAD_URL}" -o "${tmp_tgz}"
    tar -xzf "${tmp_tgz}" -C "${install_root}"
    rm -f "${tmp_tgz}"

    local installer
    installer="$(find "${install_root}" -maxdepth 3 -name 'install.sh' -type f | head -n 1 || true)"
    if [[ -z "${installer}" ]]; then
        log_error "install.sh not found inside ${CLAYD_DOWNLOAD_URL}."
        exit 1
    fi

    local inst_dir
    inst_dir="$(dirname "${installer}")"
    chmod +x "${installer}"
    (cd "${inst_dir}" && bash ./install.sh)
    hash -r

    if ! command -v clayd >/dev/null 2>&1; then
        log_error "clayd installation completed, but 'clayd' binary was not found on PATH (${PATH})."
        exit 1
    fi
    log_success "clayd installed: $(command -v clayd)"
}

install_all_tools() {
    log_info "Checking and installing required tools automatically..."

    install_pkg_if_missing curl curl
    install_pkg_if_missing python3 python3
    install_pkg_if_missing tar tar
    install_pkg_if_missing zstd zstd || true
    ensure_nodejs_18

    # Install Ollama if missing
    if ! command -v ollama >/dev/null 2>&1; then
        log_warn "Ollama not found. Installing Ollama automatically..."
        curl -fsSL https://ollama.com/install.sh | sh
    fi
    local ollama_ver
    ollama_ver="$(ollama --version 2>&1 | grep -i 'version' | head -n 1 | sed 's/^Warning: //' || echo 'installed')"
    log_success "Ollama ready: ${ollama_ver}"

    install_clayd
}

# --- Step 2: Detect Hardware (GPU, VRAM, RAM, CPU) ----------------------------
detect_hardware() {
    echo ""
    log_info "Scanning hardware (GPU, VRAM, RAM, CPU)..."

    CPU_CORES="$(nproc 2>/dev/null || echo 2)"
    if [[ -r /proc/cpuinfo ]]; then
        CPU_MODEL="$(grep -m1 -E 'model name|Hardware' /proc/cpuinfo | cut -d: -f2- | xargs 2>/dev/null || echo "Unknown CPU")"
    fi

    if [[ -r /proc/meminfo ]]; then
        RAM_TOTAL_GB="$(awk '/MemTotal/ {printf "%.1f", $2/1024/1024}' /proc/meminfo)"
        RAM_AVAIL_GB="$(awk '/MemAvailable/ {printf "%.1f", $2/1024/1024}' /proc/meminfo)"
    fi

    if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
        local gpu_lines
        gpu_lines="$(nvidia-smi --query-gpu=name,memory.total,memory.free --format=csv,noheader,nounits 2>/dev/null || true)"
        if [[ -n "${gpu_lines}" ]]; then
            GPU_COUNT="$(echo "${gpu_lines}" | wc -l | xargs)"
            GPU_NAME="$(echo "${gpu_lines}" | head -n1 | cut -d, -f1 | xargs)"
            GPU_VRAM_TOTAL_MB="$(echo "${gpu_lines}" | awk -F',' '{sum += $2} END {printf "%d", sum}')"
            GPU_VRAM_FREE_MB="$(echo "${gpu_lines}" | awk -F',' '{sum += $3} END {printf "%d", sum}')"
        fi
    fi

    local vram_gb="0.0"
    if (( GPU_VRAM_TOTAL_MB > 0 )); then
        vram_gb="$(awk -v m="${GPU_VRAM_TOTAL_MB}" 'BEGIN {printf "%.1f", m/1024}')"
    fi

    echo -e "${MAGENTA}${BOLD}--- Hardware Profile ---------------------------------------------------${NC}"
    if (( GPU_COUNT > 0 )); then
        echo -e "  ${BOLD}GPU :${NC} ${GREEN}${GPU_COUNT}x ${GPU_NAME}${NC} (${vram_gb} GB total VRAM)"
    else
        echo -e "  ${BOLD}GPU :${NC} ${RED}None detected (CPU mode — slow!)${NC}"
    fi
    echo -e "  ${BOLD}RAM :${NC} ${CYAN}${RAM_TOTAL_GB} GB${NC} total (${RAM_AVAIL_GB} GB available)"
    echo -e "  ${BOLD}CPU :${NC} ${CYAN}${CPU_CORES} cores${NC} (${CPU_MODEL})"
    echo -e "${MAGENTA}${BOLD}------------------------------------------------------------------------${NC}"

    if (( GPU_COUNT == 0 )); then
        log_warn "No NVIDIA GPU detected! If on Google Colab: Runtime -> Change runtime type -> T4 / L4 / A100 GPU."
    fi
}

# --- Hardware Recommendation Helpers ------------------------------------------
# Approximate model weights size in MB (Q4_K_M defaults in Ollama)
estimate_model_mb() {
    case "$1" in
        qwen3:4b*)            echo 2700 ;;
        qwen2.5-coder:3b*)    echo 2000 ;;
        qwen2.5-coder:7b*)    echo 4800 ;;
        qwen3:8b*)            echo 5300 ;;
        qwen2.5-coder:14b*)   echo 9200 ;;
        qwen3:14b*)           echo 9500 ;;
        devstral:24b*)        echo 14600 ;;
        qwen3:30b-a3b*|qwen3-coder:30b*) echo 19000 ;;
        qwen3:32b*|qwen2.5-coder:32b*)   echo 20500 ;;
        *)                    echo 6000 ;;
    esac
}

# Approximate KV cache MB with q8_0 + flash attention
estimate_kv_mb() {
    local model="$1"
    local ctx="$2"
    local per_8k=900
    case "${model}" in
        qwen3:4b*|qwen2.5-coder:3b*) per_8k=500 ;;
        qwen3:8b*|qwen2.5-coder:7b*) per_8k=900 ;;
        qwen3:14b*|qwen2.5-coder:14b*) per_8k=1400 ;;
        qwen3:30b-a3b*|qwen3-coder:30b*) per_8k=1400 ;;
        devstral:24b*|qwen3:32b*|qwen2.5-coder:32b*) per_8k=2000 ;;
    esac
    echo $(( (ctx * per_8k) / 8192 ))
}

fits_100_gpu() {
    local model="$1"
    local ctx="$2"
    if (( GPU_VRAM_TOTAL_MB == 0 )); then
        return 1
    fi
    local model_mb kv_mb overhead_mb needed_mb
    model_mb="$(estimate_model_mb "${model}")"
    kv_mb="$(estimate_kv_mb "${model}" "${ctx}")"
    overhead_mb=850
    needed_mb=$(( model_mb + kv_mb + overhead_mb ))
    (( needed_mb <= GPU_VRAM_TOTAL_MB ))
}

pick_auto_model_and_context() {
    if (( GPU_VRAM_TOTAL_MB >= 38000 )); then
        # A100 40GB / 80GB: MoE 30B (only 3B active -> ultra fast + smart) with 64K
        SELECTED_MODEL="qwen3:30b-a3b"
        CONTEXT_LENGTH="65536"
    elif (( GPU_VRAM_TOTAL_MB >= 22500 )); then
        # L4 24GB / RTX 3090 / 4090: MoE 30B with 16K (blazing fast + 100% GPU)
        SELECTED_MODEL="qwen3:30b-a3b"
        CONTEXT_LENGTH="16384"
    elif (( GPU_VRAM_TOTAL_MB >= 14000 )); then
        # Colab T4 15GB / 16GB GPU: qwen3:8b + 32K context = super fast & 100% GPU
        SELECTED_MODEL="qwen3:8b"
        CONTEXT_LENGTH="32768"
    elif (( GPU_VRAM_TOTAL_MB >= 7500 )); then
        # 8GB-12GB GPU
        SELECTED_MODEL="qwen3:8b"
        CONTEXT_LENGTH="16384"
    elif (( GPU_VRAM_TOTAL_MB >= 4000 )); then
        # 4GB-6GB GPU
        SELECTED_MODEL="qwen3:4b"
        CONTEXT_LENGTH="8192"
    else
        # CPU fallback using RAM check
        local ram_int="${RAM_TOTAL_GB%.*}"
        if (( ram_int >= 12 )); then
            SELECTED_MODEL="qwen3:4b"
            CONTEXT_LENGTH="8192"
        else
            SELECTED_MODEL="qwen2.5-coder:3b"
            CONTEXT_LENGTH="4096"
        fi
    fi

    # Double check VRAM fit if GPU is present
    if (( GPU_VRAM_TOTAL_MB > 0 )) && ! fits_100_gpu "${SELECTED_MODEL}" "${CONTEXT_LENGTH}"; then
        CONTEXT_LENGTH="16384"
        if ! fits_100_gpu "${SELECTED_MODEL}" "${CONTEXT_LENGTH}"; then
            CONTEXT_LENGTH="8192"
        fi
    fi

    echo ""
    log_success "[AUTO] Selected Model  : ${SELECTED_MODEL} (Fast, Claude Code tool-calling ready)"
    log_success "[AUTO] Selected Context: ${CONTEXT_LENGTH} tokens (Matched to ${GPU_VRAM_TOTAL_MB} MB VRAM / ${RAM_TOTAL_GB} GB RAM / ${CPU_CORES} CPU cores)"
}

# --- Step 3: Interactive Model Selection (Recommended vs Custom) --------------
vram_badge() {
    local model="$1"
    if (( GPU_VRAM_TOTAL_MB == 0 )); then
        echo -e "${RED}[CPU ONLY]${NC}"
        return
    fi
    local model_mb
    model_mb="$(estimate_model_mb "${model}")"
    if (( model_mb + 2000 <= GPU_VRAM_TOTAL_MB )); then
        echo -e "${GREEN}[100% GPU • FAST]${NC}"
    elif (( model_mb + 900 <= GPU_VRAM_TOTAL_MB )); then
        echo -e "${YELLOW}[FITS GPU • MODERATE CTX]${NC}"
    else
        echo -e "${RED}[TOO BIG FOR VRAM]${NC}"
    fi
}

choose_recommended_model() {
    echo ""
    echo -e "${BOLD}Recommended Fast Models for Claude Code (Tool-Calling & Coding):${NC}"

    local best_tag="qwen3:8b"
    if (( GPU_VRAM_TOTAL_MB >= 22500 )); then
        best_tag="qwen3:30b-a3b"
    elif (( GPU_VRAM_TOTAL_MB > 0 && GPU_VRAM_TOTAL_MB < 7500 )); then
        best_tag="qwen3:4b"
    fi

    local -a rec_models=(
        "qwen3:8b|5.3 GB|Very fast, strong tool-calling & coding (Ideal for T4 15GB)"
        "qwen2.5-coder:7b|4.8 GB|Ultra-fast pure code generation"
        "qwen3:14b|9.5 GB|Smarter reasoning & multi-file coding (T4 15GB+)"
        "qwen2.5-coder:14b|9.2 GB|High-accuracy code generation (16GB+ GPU)"
        "qwen3:30b-a3b|19.0 GB|MoE 30B (3B active) — blazing fast & very smart (24GB+ GPU)"
        "qwen3-coder:30b|19.0 GB|Agentic coding specialist MoE (24GB+ GPU)"
        "qwen3:4b|2.7 GB|Lightweight ultra-fast (4-6GB GPU)"
    )

    local idx=1
    for entry in "${rec_models[@]}"; do
        IFS='|' read -r tag size desc <<< "${entry}"
        local badge rec_mark=""
        badge="$(vram_badge "${tag}")"
        if [[ "${tag}" == "${best_tag}" ]]; then
            rec_mark=" ${CYAN}${BOLD}★ BEST FOR YOUR GPU${NC}"
        fi
        printf "  ${CYAN}%d)${NC} %-18s ${DIM}(%s)${NC} %b%b\n     ${DIM}%s${NC}\n" \
            "${idx}" "${tag}" "${size}" "${badge}" "${rec_mark}" "${desc}"
        ((idx++))
    done
    echo -e "  ${YELLOW}0)${NC} Back"
    echo ""

    local ch=""
    while true; do
        read -r -p "Choose a recommended model [1-$((idx-1)), or 0 to go back]: " ch
        if [[ "${ch}" == "0" ]]; then
            return 1
        elif [[ "${ch}" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch < idx )); then
            IFS='|' read -r SELECTED_MODEL _ _ <<< "${rec_models[$((ch-1))]}"
            return 0
        fi
        log_warn "Invalid choice."
    done
}

choose_custom_model() {
    echo ""
    echo -e "${BOLD}Enter a Custom Ollama Model:${NC}"
    echo -e "${DIM}Examples: qwen3:8b, qwen3:30b-a3b, devstral:24b, deepseek-r1:14b, glm-4.7-flash${NC}"
    echo -e "${DIM}Browse all models at: https://ollama.com/library${NC}"
    echo ""
    local tag=""
    while true; do
        read -r -p "Model tag (or 'back'): " tag
        tag="$(echo "${tag}" | xargs)"
        if [[ "${tag}" == "back" ]]; then
            return 1
        elif [[ -n "${tag}" ]]; then
            SELECTED_MODEL="${tag}"
            return 0
        fi
        log_warn "Model name cannot be empty."
    done
}

select_model_interactive() {
    # Check locally installed models quickly if ollama serve is already up or via disk
    local -a installed_models=()
    if pgrep -x ollama >/dev/null 2>&1; then
        mapfile -t installed_models < <(OLLAMA_HOST="127.0.0.1:${OLLAMA_INTERNAL_PORT}" ollama list 2>/dev/null | awk 'NR>1 && NF>0 {print $1}' || true)
    fi

    while true; do
        echo ""
        echo -e "${BOLD}Step 1 — Choose how to pick your AI model:${NC}"
        echo -e "  ${CYAN}1)${NC} Choose from ${GREEN}Recommended Models${NC} ${DIM}(Matched to your GPU & speed)${NC}"
        echo -e "  ${CYAN}2)${NC} Enter a ${YELLOW}Custom Model${NC} ${DIM}(Any Ollama tag you want)${NC}"
        if (( ${#installed_models[@]} > 0 )); then
            echo -e "  ${CYAN}3)${NC} Pick from ${BLUE}Already Installed Models${NC} ${DIM}(${#installed_models[@]} found)${NC}"
        fi
        echo ""

        local mode_choice=""
        read -r -p "Select option: " mode_choice
        case "${mode_choice}" in
            1)
                if choose_recommended_model; then
                    break
                fi
                ;;
            2)
                if choose_custom_model; then
                    break
                fi
                ;;
            3)
                if (( ${#installed_models[@]} > 0 )); then
                    echo ""
                    echo -e "${BOLD}Locally Installed Models:${NC}"
                    local i=1
                    for m in "${installed_models[@]}"; do
                        echo -e "  ${CYAN}${i})${NC} ${m}"
                        ((i++))
                    done
                    echo -e "  ${YELLOW}0)${NC} Back"
                    local m_sel=""
                    read -r -p "Select model [1-${#installed_models[@]}]: " m_sel
                    if [[ "${m_sel}" =~ ^[0-9]+$ ]] && (( m_sel >= 1 && m_sel <= ${#installed_models[@]} )); then
                        SELECTED_MODEL="${installed_models[$((m_sel-1))]}"
                        break
                    fi
                else
                    log_warn "No installed models option available."
                fi
                ;;
            *)
                log_warn "Please enter 1 or 2."
                ;;
        esac
    done

    log_success "Selected model: ${SELECTED_MODEL}"
}

# --- Step 4: Interactive Context Length Selection -----------------------------
select_context_interactive() {
    echo ""
    echo -e "${BOLD}Step 2 — Choose Context Window Size for '${SELECTED_MODEL}':${NC}"
    echo -e "${DIM}(Claude Code needs >= 8192 tokens for system prompt & tools; 16384-32768 is ideal)${NC}"
    echo ""

    local -a ctx_opts=(8192 16384 32768 65536)
    local best_ctx=16384
    if fits_100_gpu "${SELECTED_MODEL}" 32768 && (( GPU_VRAM_TOTAL_MB >= 14000 )); then
        best_ctx=32768
    elif fits_100_gpu "${SELECTED_MODEL}" 16384; then
        best_ctx=16384
    else
        best_ctx=8192
    fi

    local i=1
    for c in "${ctx_opts[@]}"; do
        local fit_note=""
        local rec_note=""
        if (( GPU_VRAM_TOTAL_MB > 0 )); then
            if fits_100_gpu "${SELECTED_MODEL}" "${c}"; then
                fit_note="${GREEN}[Fits 100% GPU]${NC}"
            else
                fit_note="${YELLOW}[May spill to CPU/RAM]${NC}"
            fi
        fi
        if (( c == best_ctx )); then
            rec_note=" ${CYAN}${BOLD}★ RECOMMENDED${NC}"
        fi
        printf "  ${CYAN}%d)${NC} %-7s tokens  %b%b\n" "${i}" "${c}" "${fit_note}" "${rec_note}"
        ((i++))
    done
    echo -e "  ${CYAN}5)${NC} Custom token size"
    echo ""

    local choice=""
    while true; do
        read -r -p "Choose context size [1-5]: " choice
        case "${choice}" in
            1) CONTEXT_LENGTH="8192"; break ;;
            2) CONTEXT_LENGTH="16384"; break ;;
            3) CONTEXT_LENGTH="32768"; break ;;
            4) CONTEXT_LENGTH="65536"; break ;;
            5)
                local custom_ctx=""
                read -r -p "Enter context size (e.g. 24576): " custom_ctx
                if [[ "${custom_ctx}" =~ ^[0-9]+$ ]] && (( custom_ctx >= 2048 )); then
                    CONTEXT_LENGTH="${custom_ctx}"
                    break
                fi
                log_warn "Enter a valid number >= 2048."
                ;;
            *) log_warn "Please enter 1-5." ;;
        esac
    done

    log_success "Selected context length: ${CONTEXT_LENGTH} tokens"
}

# --- Step 5: Start Ollama on Internal Port with GPU Optimizations -------------
start_ollama_daemon() {
    local use_flash="${1:-1}"
    echo ""
    log_info "Starting Ollama daemon (Context: ${CONTEXT_LENGTH}, Flash-Attn: ${use_flash})..."

    if pgrep -x ollama >/dev/null 2>&1; then
        pkill -x ollama || true
        sleep 2
    fi

    export OLLAMA_HOST="127.0.0.1:${OLLAMA_INTERNAL_PORT}"
    export OLLAMA_ORIGINS="*"
    export OLLAMA_KEEP_ALIVE="${KEEP_ALIVE}"
    export OLLAMA_CONTEXT_LENGTH="${CONTEXT_LENGTH}"
    export OLLAMA_NUM_PARALLEL="1"

    if (( GPU_COUNT > 0 )) && [[ "${use_flash}" == "1" ]]; then
        export OLLAMA_FLASH_ATTENTION="1"
        export OLLAMA_KV_CACHE_TYPE="q8_0"
    else
        unset OLLAMA_FLASH_ATTENTION OLLAMA_KV_CACHE_TYPE || true
    fi

    nohup ollama serve > "${OLLAMA_LOG}" 2>&1 &

    local ready=0
    for _ in $(seq 1 30); do
        if curl -sf "http://127.0.0.1:${OLLAMA_INTERNAL_PORT}/api/tags" >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 1
    done

    if [[ "${ready}" -ne 1 ]]; then
        log_error "Ollama failed to start. Last log lines:"
        tail -n 25 "${OLLAMA_LOG}" || true
        exit 1
    fi

    # Verify Ollama supports native /v1/messages (upgrading automatically if outdated)
    local msg_code
    msg_code="$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:${OLLAMA_INTERNAL_PORT}/v1/messages" -H "Content-Type: application/json" -d '{}' || echo "000")"
    if [[ "${msg_code}" == "404" ]]; then
        log_warn "Installed Ollama is outdated (lacks /v1/messages). Upgrading Ollama automatically..."
        pkill -x ollama || true
        sleep 1
        curl -fsSL https://ollama.com/install.sh | sh
        nohup ollama serve > "${OLLAMA_LOG}" 2>&1 &
        for _ in $(seq 1 30); do
            if curl -sf "http://127.0.0.1:${OLLAMA_INTERNAL_PORT}/api/tags" >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
    fi

    log_success "Ollama ready on 127.0.0.1:${OLLAMA_INTERNAL_PORT} (Context: ${CONTEXT_LENGTH})."
}

pull_model_clean() {
    local model_name="$1"
    log_info "Downloading model '${model_name}'..."
    if ! python3 - "${OLLAMA_INTERNAL_PORT}" "${model_name}" <<'PULLPY'
import http.client
import json
import sys

port = int(sys.argv[1])
model = sys.argv[2]
conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1800)
body = json.dumps({"model": model, "stream": True})
conn.request("POST", "/api/pull", body=body, headers={"Content-Type": "application/json"})
resp = conn.getresponse()
if resp.status != 200:
    sys.exit(1)

last_pct = -10
last_status = ""
while True:
    line = resp.readline()
    if not line:
        break
    try:
        ev = json.loads(line.decode("utf-8"))
    except Exception:
        continue
    if "error" in ev:
        print(f"[ERR]  {ev['error']}", file=sys.stderr, flush=True)
        sys.exit(1)
    status = ev.get("status", "")
    total = ev.get("total") or 0
    completed = ev.get("completed") or 0
    if total > 0:
        pct = int((completed * 100) / total)
        if pct >= last_pct + 10 or pct == 100:
            last_pct = pct
            gb_done = completed / (1024 ** 3)
            gb_tot = total / (1024 ** 3)
            print(f"  [PULL] {pct:3d}% ({gb_done:.1f} / {gb_tot:.1f} GB)", flush=True)
    elif status and status != last_status:
        last_status = status
        print(f"  [PULL] {status}", flush=True)
PULLPY
    then
        ollama pull "${model_name}"
    fi
    log_success "Model '${model_name}' downloaded."
}

# --- Step 6: Pull, Load, and Verify 100% GPU Execution ------------------------
pull_load_and_verify_gpu() {
    export OLLAMA_HOST="127.0.0.1:${OLLAMA_INTERNAL_PORT}"

    if ! ollama list 2>/dev/null | awk 'NR>1 {print $1}' | grep -Fxq "${SELECTED_MODEL}"; then
        pull_model_clean "${SELECTED_MODEL}"
    else
        log_success "Model '${SELECTED_MODEL}' is already downloaded."
    fi

    while true; do
        log_info "Freeing VRAM from any previously loaded models..."
        mapfile -t running_models < <(ollama ps 2>/dev/null | awk 'NR>1 && NF>0 {print $1}')
        for rm_m in "${running_models[@]}"; do
            ollama stop "${rm_m}" >/dev/null 2>&1 || true
        done

        log_info "Loading '${SELECTED_MODEL}' into GPU memory (Context: ${CONTEXT_LENGTH})..."
        if ! curl -sf "http://127.0.0.1:${OLLAMA_INTERNAL_PORT}/api/generate" \
            -H "Content-Type: application/json" \
            -d "{\"model\":\"${SELECTED_MODEL}\",\"keep_alive\":\"${KEEP_ALIVE}\",\"options\":{\"num_ctx\":${CONTEXT_LENGTH}}}" >/dev/null; then
            log_warn "Load failed with Flash-Attention/q8_0; retrying with standard KV settings..."
            start_ollama_daemon 0
            curl -sf "http://127.0.0.1:${OLLAMA_INTERNAL_PORT}/api/generate" \
                -H "Content-Type: application/json" \
                -d "{\"model\":\"${SELECTED_MODEL}\",\"keep_alive\":\"${KEEP_ALIVE}\",\"options\":{\"num_ctx\":${CONTEXT_LENGTH}}}" >/dev/null
        fi

        echo ""
        echo -e "${BOLD}--- GPU Execution Verification -----------------------------------------${NC}"
        local ps_output
        ps_output="$(ollama ps 2>/dev/null || true)"
        echo "${ps_output}"

        if (( GPU_COUNT > 0 )) && command -v nvidia-smi >/dev/null 2>&1; then
            local gpu_stats
            gpu_stats="$(nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader 2>/dev/null || true)"
            [[ -n "${gpu_stats}" ]] && log_info "NVIDIA GPU: ${gpu_stats}"
        fi
        echo -e "${BOLD}------------------------------------------------------------------------${NC}"

        if echo "${ps_output}" | grep -q "100% GPU"; then
            log_success "VERIFIED: '${SELECTED_MODEL}' is running 100% on GPU with ${CONTEXT_LENGTH} context!"
            break
        elif (( GPU_COUNT == 0 )); then
            log_warn "Running on CPU (no GPU present)."
            break
        else
            log_warn "Model is NOT 100% on GPU (partial CPU offload detected — will be slower!)."
            if (( AUTO_MODE == 1 )); then
                if (( CONTEXT_LENGTH > 8192 )); then
                    CONTEXT_LENGTH=$(( CONTEXT_LENGTH / 2 ))
                    log_warn "[AUTO] Reducing context to ${CONTEXT_LENGTH} to fit 100% on GPU..."
                    start_ollama_daemon 1
                    continue
                elif [[ "${SELECTED_MODEL}" != "qwen3:8b" && "${SELECTED_MODEL}" != "qwen3:4b" ]]; then
                    SELECTED_MODEL="qwen3:8b"
                    log_warn "[AUTO] Switching to faster '${SELECTED_MODEL}' to fit 100% on GPU..."
                    pull_model_clean "${SELECTED_MODEL}"
                    continue
                else
                    log_warn "[AUTO] Continuing with current offload."
                    break
                fi
            else
                echo ""
                echo -e "${YELLOW}Model + ${CONTEXT_LENGTH} context exceeded VRAM and spilled to CPU.${NC}"
                echo -e "  ${CYAN}1)${NC} Reduce context length automatically to fit 100% GPU (Recommended)"
                echo -e "  ${CYAN}2)${NC} Choose a smaller/faster model"
                echo -e "  ${CYAN}3)${NC} Continue anyway"
                local gpu_fix=""
                read -r -p "Choose [1-3]: " gpu_fix
                case "${gpu_fix}" in
                    1)
                        if (( CONTEXT_LENGTH > 4096 )); then
                            CONTEXT_LENGTH=$(( CONTEXT_LENGTH / 2 ))
                            start_ollama_daemon 1
                        else
                            log_warn "Context is already small (${CONTEXT_LENGTH}). Try choosing a smaller model."
                        fi
                        ;;
                    2)
                        select_model_interactive
                        if ! ollama list 2>/dev/null | awk 'NR>1 {print $1}' | grep -Fxq "${SELECTED_MODEL}"; then
                            pull_model_clean "${SELECTED_MODEL}"
                        fi
                        ;;
                    3)
                        log_warn "Continuing with partial GPU offload."
                        break
                        ;;
                    *)
                        log_warn "Invalid option."
                        ;;
                esac
            fi
        fi
    done
}

# --- Step 7: Smart Anthropic <-> Ollama Gateway Proxy -------------------------
start_gateway_proxy() {
    echo ""
    log_info "Starting Smart Anthropic-Compatible Gateway Proxy on port ${GATEWAY_PORT}..."

    cat > "${PROXY_SCRIPT}" <<'PYEOF'
#!/usr/bin/env python3
import http.client
import http.server
import json
import os
import sys
import threading
import time

OLLAMA_HOST = os.environ.get("OLLAMA_INTERNAL_HOST", "127.0.0.1")
OLLAMA_PORT = int(os.environ.get("OLLAMA_INTERNAL_PORT", "11435"))
GATEWAY_PORT = int(os.environ.get("GATEWAY_PORT", "11434"))
DEFAULT_MODEL = os.environ.get("SELECTED_MODEL", "qwen3:8b")
MAX_CONTEXT = int(os.environ.get("CONTEXT_LENGTH", "16384"))

SPOOFED_CLAUDE_MODELS = [
    "claude-sonnet-4-5-20250929",
    "claude-opus-4-1-20250805",
    "claude-haiku-4-5-20251001",
    "claude-sonnet-4-20250514",
    "claude-3-7-sonnet-20250219",
    "claude-3-5-sonnet-20241022",
    "claude-sonnet-4-6",
    "claude-opus-4-6",
]

UNSUPPORTED_TOP_KEYS = (
    "output_config",
    "context_management",
    "betas",
    "container",
    "mcp_servers",
    "service_tier",
    "inference_geo",
    "speed",
    "thinking",
)


def strip_cache_control(obj):
    if isinstance(obj, dict):
        obj.pop("cache_control", None)
        for v in obj.values():
            strip_cache_control(v)
    elif isinstance(obj, list):
        for item in obj:
            strip_cache_control(item)


def is_anthropic_alias(name: str) -> bool:
    if not name:
        return True
    low = name.lower()
    return (
        low.startswith("claude")
        or low.startswith("anthropic.")
        or low in ("sonnet", "opus", "haiku", "auto", "default")
    )


def sanitize_anthropic_payload(payload):
    requested_model = payload.get("model") or SPOOFED_CLAUDE_MODELS[0]
    target_model = DEFAULT_MODEL if is_anthropic_alias(requested_model) else requested_model

    strip_cache_control(payload)
    for k in UNSUPPORTED_TOP_KEYS:
        payload.pop(k, None)

    payload["model"] = target_model

    # Normalize system blocks -> single string (universal compatibility)
    sys_val = payload.get("system")
    if isinstance(sys_val, list):
        parts = []
        for blk in sys_val:
            if isinstance(blk, dict):
                txt = blk.get("text", "")
                if txt:
                    parts.append(txt)
            elif isinstance(blk, str) and blk:
                parts.append(blk)
        if parts:
            payload["system"] = "\n\n".join(parts)
        else:
            payload.pop("system", None)

    # Filter tools: drop Anthropic server-side built-in tools lacking input_schema
    tools = payload.get("tools")
    if isinstance(tools, list):
        clean_tools = []
        for t in tools:
            if isinstance(t, dict) and t.get("name") and "input_schema" in t:
                t.pop("defer_loading", None)
                t.pop("strict", None)
                t.pop("cache_control", None)
                clean_tools.append(t)
        if clean_tools:
            payload["tools"] = clean_tools
        else:
            payload.pop("tools", None)

    # Normalize tool_choice
    tc = payload.get("tool_choice")
    if isinstance(tc, dict):
        tc.pop("disable_parallel_tool_use", None)
        if "tools" not in payload:
            payload.pop("tool_choice", None)

    # Clean messages (strip thinking/signature blocks and empty text blocks)
    msgs = payload.get("messages")
    if isinstance(msgs, list):
        for msg in msgs:
            if not isinstance(msg, dict):
                continue
            content = msg.get("content")
            if isinstance(content, list):
                new_blocks = []
                for blk in content:
                    if not isinstance(blk, dict):
                        continue
                    btype = blk.get("type")
                    if btype in ("thinking", "redacted_thinking"):
                        continue
                    if btype == "text" and not blk.get("text"):
                        continue
                    blk.pop("signature", None)
                    new_blocks.append(blk)
                if not new_blocks:
                    new_blocks = [{"type": "text", "text": " "}]
                msg["content"] = new_blocks

    # Clamp max_tokens safely
    max_tok = payload.get("max_tokens")
    safe_cap = max(4096, min(16384, MAX_CONTEXT))
    if not isinstance(max_tok, int) or max_tok <= 0:
        payload["max_tokens"] = 4096
    elif max_tok > safe_cap:
        payload["max_tokens"] = safe_cap

    return payload, requested_model


def rewrite_model_in_obj(obj, requested_model: str):
    if isinstance(obj, dict):
        if "model" in obj:
            obj["model"] = requested_model
        if "message" in obj and isinstance(obj["message"], dict):
            if "model" in obj["message"]:
                obj["message"]["model"] = requested_model
            usage = obj["message"].get("usage")
            if isinstance(usage, dict):
                usage.setdefault("input_tokens", 0)
                usage.setdefault("output_tokens", 0)


class GatewayHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        return

    def _send_cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "*")

    def _send_json(self, code: int, obj: dict):
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self._send_cors()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
        self.wfile.flush()

    def _send_chunk(self, data: bytes):
        if not data:
            return
        self.wfile.write(f"{len(data):x}\r\n".encode("ascii") + data + b"\r\n")
        self.wfile.flush()

    def _end_chunks(self):
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    def do_OPTIONS(self):
        self.send_response(204)
        self._send_cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _read_body(self) -> bytes:
        cl = self.headers.get("Content-Length")
        if cl:
            return self.rfile.read(int(cl))
        return b""

    def do_GET(self):
        path_only = "/" + self.path.split("?")[0].lstrip("/")
        if path_only in ("/", "/health"):
            self._send_json(200, {
                "status": "ok",
                "gateway": "anthropic-ollama-smart-proxy",
                "active_model": DEFAULT_MODEL,
                "context_length": MAX_CONTEXT,
            })
            return

        if path_only == "/v1/models":
            now = int(time.time())
            data = [
                {
                    "id": m,
                    "object": "model",
                    "created": now,
                    "owned_by": "anthropic",
                    "type": "model",
                    "display_name": m,
                }
                for m in SPOOFED_CLAUDE_MODELS
            ]
            try:
                conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=15)
                conn.request("GET", "/v1/models")
                resp = conn.getresponse()
                if resp.status == 200:
                    upstream = json.loads(resp.read().decode("utf-8"))
                    for item in upstream.get("data", []):
                        data.append(item)
                conn.close()
            except Exception:
                pass
            self._send_json(200, {"object": "list", "data": data})
            return

        self._proxy_request("GET", b"")

    def do_POST(self):
        body = self._read_body()
        path_only = "/" + self.path.split("?")[0].lstrip("/")

        # Claude Code token counter endpoint (prevents 404)
        if path_only == "/v1/messages/count_tokens":
            est = max(1, int(len(body) / 3.5))
            self._send_json(200, {"input_tokens": est})
            return

        # Telemetry / event logging endpoints (prevents 404 warnings)
        if path_only.startswith("/api/event_logging"):
            self._send_json(200, {})
            return

        # Primary Anthropic Messages API handler
        if path_only == "/v1/messages":
            self._handle_anthropic_messages(body)
            return

        # OpenAI / Ollama endpoints: map any claude-* model name to DEFAULT_MODEL
        if body and path_only in ("/v1/chat/completions", "/v1/completions", "/api/chat", "/api/generate"):
            try:
                payload = json.loads(body.decode("utf-8"))
                if is_anthropic_alias(payload.get("model", "")):
                    payload["model"] = DEFAULT_MODEL
                    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            except Exception:
                pass

        self._proxy_request("POST", body)

    def do_DELETE(self):
        self._proxy_request("DELETE", self._read_body())

    def _handle_anthropic_messages(self, body: bytes):
        try:
            payload = json.loads(body.decode("utf-8"))
        except Exception as e:
            self._send_json(400, {"type": "error", "error": {"type": "invalid_request_error", "message": str(e)}})
            return

        is_stream = bool(payload.get("stream", False))
        clean_payload, requested_model = sanitize_anthropic_payload(payload)
        encoded = json.dumps(clean_payload, ensure_ascii=False).encode("utf-8")

        headers = {
            "Content-Type": "application/json",
            "Content-Length": str(len(encoded)),
        }
        if self.headers.get("anthropic-version"):
            headers["anthropic-version"] = self.headers["anthropic-version"]

        conn = None
        try:
            if is_stream:
                self.send_response(200)
                self._send_cors()
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()

                result = {"resp": None, "err": None}
                done_ev = threading.Event()

                def fetch_upstream():
                    nonlocal conn
                    try:
                        conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=600)
                        conn.request("POST", "/v1/messages", body=encoded, headers=headers)
                        result["resp"] = conn.getresponse()
                    except Exception as exc:
                        result["err"] = exc
                    finally:
                        done_ev.set()

                t = threading.Thread(target=fetch_upstream, daemon=True)
                t.start()

                ping_frame = b'event: ping\ndata: {"type": "ping"}\n\n'
                while not done_ev.wait(timeout=8.0):
                    self._send_chunk(ping_frame)

                if result["err"] is not None:
                    err_obj = {"type": "error", "error": {"type": "api_error", "message": str(result["err"])}}
                    self._send_chunk(b"event: error\ndata: " + json.dumps(err_obj).encode("utf-8") + b"\n\n")
                    self._end_chunks()
                    return

                resp = result["resp"]
                if resp.status != 200:
                    err_body = resp.read().decode("utf-8", errors="replace")
                    err_obj = {"type": "error", "error": {"type": "api_error", "message": f"Ollama HTTP {resp.status}: {err_body}"}}
                    self._send_chunk(b"event: error\ndata: " + json.dumps(err_obj).encode("utf-8") + b"\n\n")
                    self._end_chunks()
                    return

                while True:
                    line = resp.readline()
                    if not line:
                        break
                    if line.startswith(b"data: "):
                        raw_json = line[6:].strip()
                        if raw_json and raw_json != b"[DONE]":
                            try:
                                obj = json.loads(raw_json.decode("utf-8"))
                                rewrite_model_in_obj(obj, requested_model)
                                line = b"data: " + json.dumps(obj, ensure_ascii=False).encode("utf-8") + b"\n"
                            except Exception:
                                pass
                    self._send_chunk(line)
                self._end_chunks()
            else:
                conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=600)
                conn.request("POST", "/v1/messages", body=encoded, headers=headers)
                resp = conn.getresponse()
                resp_body = resp.read()
                try:
                    obj = json.loads(resp_body.decode("utf-8"))
                    rewrite_model_in_obj(obj, requested_model)
                    self._send_json(resp.status, obj)
                except Exception:
                    self.send_response(resp.status)
                    self._send_cors()
                    self.send_header("Content-Type", resp.getheader("Content-Type") or "application/json")
                    self.send_header("Content-Length", str(len(resp_body)))
                    self.end_headers()
                    self.wfile.write(resp_body)
                    self.wfile.flush()
        except Exception as e:
            if not is_stream:
                self._send_json(502, {
                    "type": "error",
                    "error": {"type": "api_error", "message": f"Gateway proxy error: {e}"}
                })
        finally:
            if conn:
                conn.close()

    def _proxy_request(self, method: str, body: bytes):
        headers = {}
        for k, v in self.headers.items():
            lk = k.lower()
            if lk in ("host", "content-length", "connection", "accept-encoding"):
                continue
            headers[k] = v
        if body:
            headers["Content-Length"] = str(len(body))

        conn = None
        try:
            req_path = "/" + self.path.lstrip("/")
            conn = http.client.HTTPConnection(OLLAMA_HOST, OLLAMA_PORT, timeout=600)
            conn.request(method, req_path, body=body if body else None, headers=headers)
            resp = conn.getresponse()

            ct = resp.getheader("Content-Type") or "application/octet-stream"
            cl = resp.getheader("Content-Length")

            self.send_response(resp.status)
            self._send_cors()
            self.send_header("Content-Type", ct)

            if cl is not None and "text/event-stream" not in ct:
                data = resp.read()
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                self.wfile.flush()
            else:
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                while True:
                    chunk = resp.readline() if "text/event-stream" in ct else resp.read(8192)
                    if not chunk:
                        break
                    self._send_chunk(chunk)
                self._end_chunks()
        except Exception as e:
            self._send_json(502, {"error": f"Upstream error: {e}"})
        finally:
            if conn:
                conn.close()


class ReusableThreadingHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    server = ReusableThreadingHTTPServer(("0.0.0.0", GATEWAY_PORT), GatewayHandler)
    print(f"Smart Anthropic-Ollama Gateway listening on 0.0.0.0:{GATEWAY_PORT} -> {OLLAMA_HOST}:{OLLAMA_PORT} (model={DEFAULT_MODEL})", flush=True)
    server.serve_forever()
PYEOF

    # Kill any stale proxy on GATEWAY_PORT
    pkill -f "${PROXY_SCRIPT}" 2>/dev/null || true
    sleep 1

    OLLAMA_INTERNAL_HOST="127.0.0.1" \
    OLLAMA_INTERNAL_PORT="${OLLAMA_INTERNAL_PORT}" \
    GATEWAY_PORT="${GATEWAY_PORT}" \
    SELECTED_MODEL="${SELECTED_MODEL}" \
    CONTEXT_LENGTH="${CONTEXT_LENGTH}" \
    nohup python3 "${PROXY_SCRIPT}" > "${PROXY_LOG}" 2>&1 &
    PROXY_PID=$!

    local ok=0
    for _ in $(seq 1 15); do
        if curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1; then
            ok=1
            break
        fi
        sleep 0.5
    done

    if [[ "${ok}" -ne 1 ]]; then
        log_error "Smart Gateway Proxy failed to start. Log:"
        cat "${PROXY_LOG}" || true
        exit 1
    fi
    log_success "Smart Anthropic-Ollama Gateway active on port ${GATEWAY_PORT} (Anthropic model aliasing enabled)."
}

# --- Step 8: Activate Key, Start clayd Tunnel & Verify ------------------------
start_clayd_tunnel() {
    echo ""
    log_info "Activating clayd API key against ${CLAYD_RELAY}..."
    local act_log="/tmp/clayd_activate.log"
    if ! clayd activate --api-key "${CLAYD_API_KEY}" --server "${CLAYD_RELAY}" > "${act_log}" 2>&1; then
        log_error "clayd activate failed:"
        cat "${act_log}" >&2 || true
        exit 1
    fi
    rm -f "${act_log}"

    if ! clayd whoami >/dev/null 2>&1; then
        log_error "clayd whoami failed after activation."
        clayd whoami >&2 || true
        exit 1
    fi
    log_success "clayd key activated and verified."

    rm -f "${TUNNEL_LOG}"
    log_info "Starting clayd tunnel '${CLAYD_NAME}' -> http://127.0.0.1:${GATEWAY_PORT}..."
    setsid clayd -i "http://127.0.0.1:${GATEWAY_PORT}" -o -n "${CLAYD_NAME}" \
        --server "${CLAYD_RELAY}" > "${TUNNEL_LOG}" 2>&1 &
    TUNNEL_PID=$!

    TUNNEL_URL=""
    for _ in $(seq 1 50); do
        TUNNEL_URL="$(sed -n 's/^\[+\] Public URL: //p' "${TUNNEL_LOG}" | head -n1 | tr -d '\r' | xargs || true)"
        if [[ -n "${TUNNEL_URL}" ]]; then
            break
        fi
        if ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
            log_error "clayd exited before becoming ready:"
            cat "${TUNNEL_LOG}" >&2 || true
            exit 1
        fi
        sleep 0.5
    done

    if [[ -z "${TUNNEL_URL}" ]]; then
        log_error "clayd did not become ready within 25s. Log output:"
        cat "${TUNNEL_LOG}" >&2 || true
        exit 1
    fi

    TUNNEL_BASE_URL="${TUNNEL_URL%/}"
    log_info "Verifying end-to-end clayd tunnel connectivity..."
    local verified=0
    for _ in $(seq 1 6); do
        if curl -fsS -H "Authorization: Bearer ${CLAYD_API_KEY}" "${TUNNEL_BASE_URL}/__clayd/ping" >/dev/null 2>&1 \
            && curl -fsS "${TUNNEL_BASE_URL}/health" >/dev/null 2>&1; then
            verified=1
            break
        fi
        sleep 1
    done

    if [[ "${verified}" -ne 1 ]]; then
        log_error "clayd tunnel failed end-to-end verification (${TUNNEL_URL}). Log output:"
        cat "${TUNNEL_LOG}" >&2 || true
        exit 1
    fi

    log_success "Tunnel active & verified: ${TUNNEL_URL}"
}

# --- Step 9: Platform Choice & Copy-Paste Commands ----------------------------
print_windows_command() {
    echo ""
    echo -e "${YELLOW}${BOLD}=== Windows PowerShell — Copy & Paste This Command ===${NC}"
    echo -e "${DIM}(Adds the API to ~/.claude/settings.json with official Anthropic aliases & starts Claude Code)${NC}"
    echo ""
    cat <<EOF
\$d="\$env:USERPROFILE\\.claude";New-Item -ItemType Directory -Force -Path \$d|Out-Null;\$c=@{model="${CLAUDE_SONNET_ALIAS}";env=@{ANTHROPIC_BASE_URL="${TUNNEL_BASE_URL}";ANTHROPIC_AUTH_TOKEN="sk-ant-ollama-local";ANTHROPIC_API_KEY="";ANTHROPIC_MODEL="${CLAUDE_SONNET_ALIAS}";ANTHROPIC_DEFAULT_OPUS_MODEL="${CLAUDE_OPUS_ALIAS}";ANTHROPIC_DEFAULT_SONNET_MODEL="${CLAUDE_SONNET_ALIAS}";ANTHROPIC_DEFAULT_HAIKU_MODEL="${CLAUDE_HAIKU_ALIAS}";ANTHROPIC_SMALL_FAST_MODEL="${CLAUDE_HAIKU_ALIAS}";CLAUDE_CODE_SUBAGENT_MODEL="${CLAUDE_SONNET_ALIAS}";CLAUDE_CODE_MAX_CONTEXT_TOKENS="${CONTEXT_LENGTH}";CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1";CLAUDE_CODE_ATTRIBUTION_HEADER="0";DISABLE_TELEMETRY="1";DISABLE_ERROR_REPORTING="1"}}|ConvertTo-Json -Depth 4;[IO.File]::WriteAllText("\$d\\settings.json",\$c,(New-Object System.Text.UTF8Encoding \$false));if(!(Test-Path "\$env:USERPROFILE\\.claude.json")){[IO.File]::WriteAllText("\$env:USERPROFILE\\.claude.json",'{"hasCompletedOnboarding":true}',(New-Object System.Text.UTF8Encoding \$false))};claude
EOF
    echo ""
}

print_linux_command() {
    echo ""
    echo -e "${YELLOW}${BOLD}=== Linux / macOS Terminal — Copy & Paste This Command ===${NC}"
    echo -e "${DIM}(Adds the API to ~/.claude/settings.json with official Anthropic aliases & starts Claude Code)${NC}"
    echo ""
    cat <<EOF
mkdir -p ~/.claude && printf '%s\n' '{"model":"${CLAUDE_SONNET_ALIAS}","env":{"ANTHROPIC_BASE_URL":"${TUNNEL_BASE_URL}","ANTHROPIC_AUTH_TOKEN":"sk-ant-ollama-local","ANTHROPIC_API_KEY":"","ANTHROPIC_MODEL":"${CLAUDE_SONNET_ALIAS}","ANTHROPIC_DEFAULT_OPUS_MODEL":"${CLAUDE_OPUS_ALIAS}","ANTHROPIC_DEFAULT_SONNET_MODEL":"${CLAUDE_SONNET_ALIAS}","ANTHROPIC_DEFAULT_HAIKU_MODEL":"${CLAUDE_HAIKU_ALIAS}","ANTHROPIC_SMALL_FAST_MODEL":"${CLAUDE_HAIKU_ALIAS}","CLAUDE_CODE_SUBAGENT_MODEL":"${CLAUDE_SONNET_ALIAS}","CLAUDE_CODE_MAX_CONTEXT_TOKENS":"${CONTEXT_LENGTH}","CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC":"1","CLAUDE_CODE_ATTRIBUTION_HEADER":"0","DISABLE_TELEMETRY":"1","DISABLE_ERROR_REPORTING":"1"}}' > ~/.claude/settings.json && ([ -f ~/.claude.json ] || printf '%s\n' '{"hasCompletedOnboarding":true}' > ~/.claude.json) && claude
EOF
    echo ""
}

choose_platform_and_print() {
    echo ""
    echo -e "${GREEN}${BOLD}========================================================================${NC}"
    echo -e "${GREEN}${BOLD}  GATEWAY READY — CLAUDE CODE & IDE INTEGRATION                         ${NC}"
    echo -e "${GREEN}${BOLD}========================================================================${NC}"
    echo -e "  ${BOLD}Tunnel URL    :${NC} ${CYAN}${TUNNEL_URL}${NC}"
    echo -e "  ${BOLD}Local Model   :${NC} ${CYAN}${SELECTED_MODEL}${NC} ${DIM}(Exposed as ${CLAUDE_SONNET_ALIAS})${NC}"
    echo -e "  ${BOLD}Context Size  :${NC} ${CYAN}${CONTEXT_LENGTH} tokens${NC}"
    echo -e "  ${BOLD}API Key       :${NC} ${CYAN}sk-ant-ollama-local${NC}"

    if (( AUTO_MODE == 1 )); then
        print_windows_command
        print_linux_command
    else
        echo ""
        echo -e "${BOLD}Step 3 — Select your client platform to get the copy-paste command:${NC}"
        echo -e "  ${CYAN}1)${NC} Windows (PowerShell)"
        echo -e "  ${CYAN}2)${NC} Linux / macOS (Terminal)"
        echo -e "  ${CYAN}3)${NC} Show Both"
        echo ""

        while true; do
            read -r -p "Choose platform [1-3]: " PLATFORM_CHOICE
            case "${PLATFORM_CHOICE}" in
                1) print_windows_command; break ;;
                2) print_linux_command; break ;;
                3) print_windows_command; print_linux_command; break ;;
                *) log_warn "Please enter 1, 2, or 3." ;;
            esac
        done
    fi

    echo -e "${DIM}Other Apps — OpenAI Base URL: ${TUNNEL_BASE_URL}/v1 | Anthropic Base URL: ${TUNNEL_BASE_URL} | Key: sk-ant-ollama-local${NC}"
    echo -e "${GREEN}${BOLD}========================================================================${NC}"
    echo -e "${DIM}Gateway & clayd tunnel running in foreground. Keep this terminal/Colab tab open. Press Ctrl+C to stop.${NC}"
}

# --- Main Execution Flow ------------------------------------------------------
main() {
    print_banner
    validate_port_and_name
    install_all_tools
    detect_hardware

    if (( AUTO_MODE == 1 )); then
        pick_auto_model_and_context
    else
        select_model_interactive
        select_context_interactive
    fi

    start_ollama_daemon 1
    pull_load_and_verify_gpu
    start_gateway_proxy
    start_clayd_tunnel
    choose_platform_and_print
    wait "${TUNNEL_PID}"
}

main
