#!/usr/bin/env bash
#=============================================================================
# dl-script — One-click deep learning environment setup for Linux
#             Linux 深度学习环境一键配置脚本
#
#   * Python managed by uv (project-style: pyproject.toml + uv.lock + .venv)
#   * Registers a Jupyter kernel visible in JupyterLab / VS Code
#   * Detects NVIDIA GPU at the system level (lspci / sysfs)
#   * Installs the NVIDIA driver when a GPU is present but the driver is not
#     (CUDA runtime ships inside the framework wheels — no CUDA Toolkit needed)
#   * PyTorch by default; interactive menu for TensorFlow / JAX / base env
#   * China mirror auto-detection (TUNA / Aliyun / hf-mirror / ghproxy)
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/luckkingboy66/dl-script/main/setup.sh -o setup.sh
#   sudo bash setup.sh              # interactive
#   sudo bash setup.sh --yes        # non-interactive, all defaults
#   bash setup.sh --help
#=============================================================================

set -Eeuo pipefail

if ((BASH_VERSINFO[0] < 4)); then
  echo "ERROR: bash >= 4 is required (found ${BASH_VERSION})." >&2
  exit 1
fi

SCRIPT_VERSION="1.0.0"

#=============================================================================
# Constants — versions and mirror URLs are centralised here for easy upgrades
#=============================================================================
DEFAULT_PYTHON="3.12"
SUPPORTED_PYTHONS=("3.10" "3.11" "3.12" "3.13")

# PyTorch wheel indexes. cu128 was removed from the stable matrix; do not add it.
TORCH_INDEX_BASE="https://download.pytorch.org/whl"
TORCH_INDEX_CN_BASE="https://mirrors.aliyun.com/pytorch-wheels"   # flat wheel dir
CU118_TORCH_SPEC="torch~=2.7.0"   # last torch release published for cu118

PYPI_CN_INDEX="https://pypi.tuna.tsinghua.edu.cn/simple"
UV_PY_MIRROR_CN="https://ghproxy.cn/https://github.com/astral-sh/python-build-standalone/releases/download"
HF_ENDPOINT_CN="https://hf-mirror.com"
UV_INSTALL_URL="https://astral.sh/uv/install.sh"
UV_INSTALL_CN_URL="https://ghproxy.cn/https://github.com/astral-sh/uv/releases/latest/download/uv-installer.sh"

MIN_DISK_GB=15
TOTAL_STEPS=9

#=============================================================================
# Runtime state
#=============================================================================
FRAMEWORK="pytorch"; FRAMEWORK_SET=false
PY_VER="$DEFAULT_PYTHON"
PROJECT_NAME="dl-env"
CUDA_CHOICE="auto"          # auto | cu130 | cu126 | cpu (cu118 via old-driver path)
MIRROR="auto"               # auto | cn | off
DRIVER_MODE="ask"           # ask | install | skip
ASSUME_YES=false
DRY_RUN=false
VERBOSE=false

GPU_PRESENT=0; DRIVER_OK=0; IS_WSL=0; IN_CONTAINER=0
DISTRO="unknown"; DISTRO_PRETTY=""; ARCH=""
SMI_BIN="nvidia-smi"; SMI_CUDA=""; DRIVER_VER=""; GPU_NAME=""
CUDA_FLAVOR=""; TORCH_INDEX_URL=""; TORCH_INDEX_FLAT=0; FLAVOR_LABEL=""
USE_CN=0; CAN_ROOT=0; SUDO=""
declare -a WARNINGS=()

# Real (non-root) user handling: when launched with sudo, user-level artifacts
# (uv, env dir, Jupyter kernel) must land in the invoking user's home.
REAL_USER="$(id -un)"; REAL_HOME="$HOME"; DROP_PRIV=0
if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
  DROP_PRIV=1
  REAL_USER="$SUDO_USER"
  REAL_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
fi
TARGET_DIR="$REAL_HOME/dl-env"

#=============================================================================
# Language / colors / logging
#=============================================================================
LANG_ZH=1
case "${LC_ALL:-}${LC_MESSAGES:-}${LANG:-}" in
  *[Uu][Tt][Ff]8* | *[Uu][Tt][Ff]-8*) LANG_ZH=1 ;;
  *) LANG_ZH=0 ;;   # terminal without UTF-8: fall back to English output
esac

# t "中文" "English" — pick message by locale capability
t() { if ((LANG_ZH)); then printf '%s' "$1"; else printf '%s' "$2"; fi; }

C_RESET="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_BOLD=""
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\033[0m' C_RED=$'\033[31m' C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m' C_BLUE=$'\033[34m' C_BOLD=$'\033[1m'
fi

info()  { echo -e "${C_BLUE}::${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}✓${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}!${C_RESET} $*"; WARNINGS+=("$*"); }
err()   { echo -e "${C_RED}✗${C_RESET} $*" >&2; }
step()  { echo -e "\n${C_BOLD}${C_BLUE}[$1/${TOTAL_STEPS}]${C_RESET} ${C_BOLD}$2${C_RESET}"; }

LOG_FILE="${TMPDIR:-/tmp}/dl-setup-$(date +%Y%m%d-%H%M%S).log"

on_error() {
  local code=$? line=${BASH_LINENO[0]:-?}
  err "$(t "脚本在第 ${line} 行失败（退出码 ${code}）。完整日志：${LOG_FILE}" \
          "Script failed at line ${line} (exit ${code}). Full log: ${LOG_FILE}")"
  err "$(t "修复问题后可直接重跑本脚本，已完成的步骤会自动跳过。" \
          "Fix the issue and re-run this script; completed steps are skipped automatically.")"
}
trap on_error ERR

on_exit() {
  # keep a copy of the log next to the environment for later debugging
  if [[ -d "$TARGET_DIR" && -f "$LOG_FILE" && $DRY_RUN == false ]]; then
    cp -f "$LOG_FILE" "$TARGET_DIR/" 2>/dev/null || true
    fix_owner "$TARGET_DIR/$(basename "$LOG_FILE")" 2>/dev/null || true
  fi
}
trap on_exit EXIT

#=============================================================================
# Helpers
#=============================================================================
run() {  # wraps every side-effecting command; honours --dry-run
  if $DRY_RUN; then echo "  [dry-run] $*"; return 0; fi
  "$@"
}

as_user() {  # run a command as the real (non-root) user with mirror env intact
  local envs=(HOME="$REAL_HOME" PATH="$REAL_HOME/.local/bin:$PATH")
  [[ -n "${UV_DEFAULT_INDEX:-}" ]] && envs+=(UV_DEFAULT_INDEX="$UV_DEFAULT_INDEX")
  [[ -n "${UV_PYTHON_INSTALL_MIRROR:-}" ]] && envs+=(UV_PYTHON_INSTALL_MIRROR="$UV_PYTHON_INSTALL_MIRROR")
  [[ -n "${HF_ENDPOINT:-}" ]] && envs+=(HF_ENDPOINT="$HF_ENDPOINT")
  if ((DROP_PRIV)); then
    sudo -u "$REAL_USER" -H env "${envs[@]}" "$@"
  else
    env "${envs[@]}" "$@"
  fi
}

in_proj() {  # run a command inside the target project dir, as the real user
  if $DRY_RUN; then echo "  [dry-run] (cd $TARGET_DIR) $*"; return 0; fi
  (cd "$TARGET_DIR" && as_user "$@")
}

fix_owner() {  # chown artifacts written by root back to the real user
  ((DROP_PRIV)) && chown -R "$REAL_USER" "$@" || true
}

ask_yn() {  # ask_yn "中文问题" "English question" default(y|n) -> exit status
  local zh=$1 en=$2 def=${3:-y} ans hint
  [[ $def == y ]] && hint="Y/n" || hint="y/N"
  if [[ $ASSUME_YES == true || ! -t 0 ]]; then
    info "$(t "$zh" "$en") -> $(t "非交互模式，采用默认值" "non-interactive, using default"): $def"
    [[ $def == y ]]; return
  fi
  read -rp "$(t "$zh" "$en") [$hint] " ans || ans=""
  ans=${ans:-$def}
  [[ ${ans,,} == y* ]]
}

probe_url() { curl -fsIL -m 6 --retry 1 -o /dev/null "$1" 2>/dev/null; }

retry3() {  # retry a command 3 times (package manager locks, flaky networks)
  local i
  for i in 1 2 3; do
    "$@" && return 0
    (( i < 3 )) && { warn "$(t "命令失败，10 秒后重试（$i/3）..." "Command failed, retrying in 10s ($i/3)...")"; sleep 10; }
  done
  return 1
}

#=============================================================================
# CLI
#=============================================================================
usage() {
  cat <<EOF
dl-script v${SCRIPT_VERSION} — $(t "Linux 深度学习环境一键配置脚本" "one-click deep learning environment setup for Linux")

$(t "用法" "Usage"): sudo bash setup.sh [options]

  --framework pytorch|tensorflow|jax|none   $(t "选择框架（默认 pytorch）" "framework to install (default: pytorch)")
  --python 3.10|3.11|3.12|3.13              $(t "Python 版本（默认 ${DEFAULT_PYTHON}）" "Python version (default: ${DEFAULT_PYTHON})")
  --dir PATH                                $(t "环境目录（默认 ~/dl-env）" "environment directory (default: ~/dl-env)")
  --name NAME                               $(t "项目/Jupyter 内核名（默认 dl-env）" "project & Jupyter kernel name (default: dl-env)")
  --cuda auto|cu130|cu126|cpu               $(t "CUDA 口味（默认 auto，按驱动自动选择）" "CUDA flavor (default: auto, chosen from your driver)")
  --mirror auto|cn|off                      $(t "国内镜像（默认 auto，按网络探测）" "China mirrors (default: auto-probe)")
  --install-driver / --skip-driver          $(t "检测到 GPU 无驱动时：强制安装 / 跳过" "force / skip NVIDIA driver installation")
  --yes, -y                                 $(t "非交互，所有询问取默认值" "non-interactive, accept all defaults")
  --dry-run                                 $(t "只打印将执行的命令，不做任何更改" "print commands without executing")
  --verbose                                 $(t "输出调试信息" "verbose output")
  --help, -h                                $(t "显示本帮助" "show this help")

$(t "提示：建议以 sudo 启动以便安装 NVIDIA 驱动；无 sudo 时驱动步骤会被跳过，其余步骤均为用户级安装。" \
   "Tip: launch with sudo so the NVIDIA driver can be installed; without sudo the driver step is skipped and everything else installs at user level.")
EOF
}

parse_args() {
  while (($#)); do
    case $1 in
      --framework) FRAMEWORK=${2:?}; FRAMEWORK_SET=true; shift 2 ;;
      --python)    PY_VER=${2:?}; shift 2 ;;
      --dir)       TARGET_DIR=${2:?}; shift 2 ;;
      --name)      PROJECT_NAME=${2:?}; shift 2 ;;
      --cuda)      CUDA_CHOICE=${2:?}; shift 2 ;;
      --mirror)    MIRROR=${2:?}; shift 2 ;;
      --install-driver) DRIVER_MODE="install"; shift ;;
      --skip-driver)    DRIVER_MODE="skip"; shift ;;
      --yes|-y)    ASSUME_YES=true; shift ;;
      --dry-run)   DRY_RUN=true; shift ;;
      --verbose)   VERBOSE=true; shift ;;
      --help|-h)   usage; exit 0 ;;
      *) err "$(t "未知参数" "Unknown option"): $1"; usage; exit 2 ;;
    esac
  done

  case $FRAMEWORK in pytorch|tensorflow|jax|none) ;; *)
    err "$(t "无效的 --framework" "Invalid --framework"): $FRAMEWORK"; exit 2 ;; esac
  case $CUDA_CHOICE in
    auto|cu130|cu126|cpu) ;;
    cu128) err "$(t "cu128 已从 PyTorch stable 矩阵移除，请改用 cu130 或 cu126。" \
                   "cu128 was removed from the PyTorch stable matrix; use cu130 or cu126.")"; exit 2 ;;
    *) err "$(t "无效的 --cuda" "Invalid --cuda"): $CUDA_CHOICE"; exit 2 ;;
  esac
  case $MIRROR in auto|cn|off) ;; *)
    err "$(t "无效的 --mirror" "Invalid --mirror"): $MIRROR"; exit 2 ;; esac
  local v_ok=0 v
  for v in "${SUPPORTED_PYTHONS[@]}"; do [[ $v == "$PY_VER" ]] && v_ok=1; done
  ((v_ok)) || { err "$(t "不支持的 Python 版本" "Unsupported Python version"): $PY_VER"; exit 2; }
  [[ $PROJECT_NAME =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || {
    err "$(t "--name 只能包含字母数字 . _ -" "--name may only contain alphanumerics . _ -")"; exit 2; }
  PROJECT_NAME=${PROJECT_NAME,,}
  # expand a leading ~ that survived quoting
  TARGET_DIR=${TARGET_DIR/#\~/$REAL_HOME}
}

#=============================================================================
# Phase 1 — preflight
#=============================================================================
phase_preflight() {
  step 1 "$(t "环境预检" "Preflight checks")"

  [[ $(uname -s) == Linux ]] || { err "$(t "本脚本仅支持 Linux。" "Linux only.")"; exit 1; }
  command -v curl >/dev/null || { err "$(t "需要 curl，请先安装（如 apt install curl）。" "curl is required; install it first (e.g. apt install curl).")"; exit 1; }

  ARCH=$(uname -m)
  case $ARCH in
    x86_64) ;;
    aarch64)
      [[ -f /etc/nv_tegra_release ]] && {
        err "$(t "检测到 NVIDIA Jetson，请使用 JetPack 官方流程配置环境。" \
               "NVIDIA Jetson detected; please use the official JetPack workflow.")"; exit 1; }
      warn "$(t "aarch64 架构：PyTorch 提供 CPU/cu130 wheel，TensorFlow/JAX 的 GPU wheel 可能缺失。" \
              "aarch64: PyTorch ships CPU/cu130 wheels; TensorFlow/JAX GPU wheels may be unavailable.")" ;;
    *) err "$(t "不支持的架构" "Unsupported architecture"): $ARCH"; exit 1 ;;
  esac

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_PRETTY="${PRETTY_NAME:-$ID}"
    case "${ID:-} ${ID_LIKE:-}" in
      *ubuntu*) DISTRO=ubuntu ;;
      *debian*) DISTRO=debian ;;
      *fedora*) DISTRO=fedora ;;
      *rhel*|*centos*|*rocky*|*almalinux*) DISTRO=rhel ;;
      *suse*)   DISTRO=suse ;;
      *arch*)   DISTRO=arch ;;
      *)        DISTRO=unknown ;;
    esac
  fi
  info "$(t "发行版" "Distro"): ${DISTRO_PRETTY:-unknown} (${DISTRO}, ${ARCH})"

  if grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease 2>/dev/null || [[ -n "${WSL_DISTRO_NAME:-}" ]]; then
    IS_WSL=1
    info "$(t "检测到 WSL2 环境：GPU 驱动由 Windows 宿主机提供，脚本不会在 WSL 内安装驱动。" \
            "WSL2 detected: the GPU driver comes from the Windows host; it will never be installed inside WSL.")"
  fi
  if [[ -f /.dockerenv || -f /run/.containerenv ]]; then
    IN_CONTAINER=1
    info "$(t "检测到容器环境：跳过驱动安装。如需 GPU 请以 docker run --gpus all 启动容器。" \
            "Container detected: driver installation is skipped. Use docker run --gpus all for GPU access.")"
  fi

  # sudo / root capability
  if [[ $EUID -eq 0 ]]; then
    CAN_ROOT=1; SUDO=""
  elif command -v sudo >/dev/null; then
    CAN_ROOT=1; SUDO="sudo"
    echo -e "${C_YELLOW}$(t "提示：建议以 ${C_BOLD}sudo bash setup.sh${C_RESET}${C_YELLOW} 启动本脚本，以便安装 NVIDIA 驱动等系统级配置。" \
      "Tip: launch this script with ${C_BOLD}sudo bash setup.sh${C_RESET}${C_YELLOW} so the NVIDIA driver and other system-level steps can be installed.")${C_RESET}"
    echo -e "${C_YELLOW}$(t "当前为普通用户：驱动安装时会通过 sudo 请求密码；其余步骤均为用户级安装。" \
      "Running as a regular user: driver installation will prompt for your sudo password; everything else installs at user level.")${C_RESET}"
  else
    CAN_ROOT=0; SUDO=""
    warn "$(t "无 root/sudo 权限：将跳过 NVIDIA 驱动安装，仅执行用户级步骤。建议改用 sudo bash setup.sh 重新运行。" \
            "No root/sudo available: NVIDIA driver installation will be skipped. Re-run with: sudo bash setup.sh")"
  fi

  if [[ ! -t 0 && $ASSUME_YES == false ]]; then
    ASSUME_YES=true
    info "$(t "检测到非交互终端（如 curl | bash）：自动启用 --yes，所有询问采用默认值。" \
            "Non-interactive stdin detected (e.g. curl | bash): enabling --yes, all prompts use defaults.")"
  fi

  # disk space on the partition holding the target dir
  local parent=$TARGET_DIR
  while [[ ! -d $parent ]]; do parent=$(dirname "$parent"); done
  local free_gb
  free_gb=$(df -Pk "$parent" 2>/dev/null | awk 'NR==2{printf "%d", $4/1024/1024}')
  if [[ -n ${free_gb:-} ]] && (( free_gb < MIN_DISK_GB )); then
    warn "$(t "磁盘剩余空间仅 ${free_gb}GB（建议 ≥ ${MIN_DISK_GB}GB），安装可能失败。" \
            "Only ${free_gb}GB free (recommended ≥ ${MIN_DISK_GB}GB); installation may fail.")"
  fi

  # mirror decision
  if [[ $MIRROR == auto ]]; then
    if probe_url "https://pypi.org/simple/"; then
      USE_CN=0
      info "$(t "网络可直连 PyPI，使用官方源。" "pypi.org reachable; using official sources.")"
    else
      USE_CN=1
      info "$(t "无法直连 PyPI，自动启用国内镜像（TUNA / Aliyun / hf-mirror）。" \
              "pypi.org unreachable; enabling China mirrors (TUNA / Aliyun / hf-mirror).")"
    fi
  elif [[ $MIRROR == cn ]]; then USE_CN=1; else USE_CN=0; fi

  if ((USE_CN)); then
    export UV_DEFAULT_INDEX="$PYPI_CN_INDEX"
    export UV_PYTHON_INSTALL_MIRROR="$UV_PY_MIRROR_CN"
    export HF_ENDPOINT="$HF_ENDPOINT_CN"
  fi
  ok "$(t "预检完成" "Preflight done")"
}

#=============================================================================
# Phase 2 — GPU hardware detection (system level, independent of nvidia-smi)
#=============================================================================
detect_gpu_hw() {
  if command -v lspci >/dev/null 2>&1; then
    lspci -nn 2>/dev/null | grep -iE '\[10de:' | grep -qiE '3d|vga|display' && return 0
  fi
  # fallback: scan sysfs for vendor 0x10de with a display-class (0x03xx) device
  local dev
  for dev in /sys/bus/pci/devices/*; do
    [[ -r $dev/vendor && -r $dev/class ]] || continue
    if [[ $(<"$dev/vendor") == 0x10de ]]; then
      case $(<"$dev/class") in 0x03*) return 0 ;; esac
    fi
  done
  return 1
}

driver_works() {
  local smi=$1
  command -v "$smi" >/dev/null 2>&1 || [[ -x $smi ]] || return 1
  if "$smi" >/dev/null 2>&1; then return 0; fi
  # binary exists but fails: broken/mismatched driver — needs a reboot, not a reinstall
  if "$smi" 2>&1 | grep -qi 'mismatch'; then
    err "$(t "检测到 'Driver/library version mismatch'：驱动已更新但内核模块未重载，重启即可解决，无需重装。" \
           "'Driver/library version mismatch' detected: the driver was updated but the kernel module was not reloaded. A reboot fixes this — no reinstall needed.")"
    exit 3
  fi
  return 1
}

phase_gpu_detect() {
  step 2 "$(t "GPU / 驱动检测（系统层）" "GPU / driver detection (system level)")"

  if ((IS_WSL)); then
    # lspci rarely shows the GPU inside WSL; the Windows driver injects nvidia-smi
    if driver_works nvidia-smi; then SMI_BIN=nvidia-smi; GPU_PRESENT=1; DRIVER_OK=1
    elif driver_works /usr/lib/wsl/lib/nvidia-smi; then SMI_BIN=/usr/lib/wsl/lib/nvidia-smi; GPU_PRESENT=1; DRIVER_OK=1
    else
      info "$(t "WSL 内未发现可用的 nvidia-smi。若本机有 NVIDIA GPU，请在 Windows 侧安装官方驱动后重试。" \
              "No working nvidia-smi inside WSL. If this machine has an NVIDIA GPU, install the official driver on the Windows side and retry.")"
    fi
  else
    if detect_gpu_hw; then
      GPU_PRESENT=1
      ok "$(t "在 PCI 总线上检测到 NVIDIA GPU。" "NVIDIA GPU found on the PCI bus.")"
    else
      info "$(t "未检测到 NVIDIA GPU，将安装 CPU 版本框架。" "No NVIDIA GPU detected; CPU builds will be installed.")"
    fi
    if ((GPU_PRESENT)) && driver_works nvidia-smi; then DRIVER_OK=1; fi
    # driver loaded but nvidia-smi missing from PATH is effectively "not working"
    if ((GPU_PRESENT)) && ((!DRIVER_OK)) && [[ -e /proc/driver/nvidia/version ]]; then
      warn "$(t "内核已加载 NVIDIA 模块但 nvidia-smi 不可用，驱动安装可能不完整。" \
              "NVIDIA kernel module loaded but nvidia-smi unusable; the driver install may be incomplete.")"
    fi
  fi

  if ((DRIVER_OK)); then
    DRIVER_VER=$("$SMI_BIN" --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d ' ')
    GPU_NAME=$("$SMI_BIN" --query-gpu=name --format=csv,noheader 2>/dev/null | head -n1)
    SMI_CUDA=$("$SMI_BIN" 2>/dev/null | grep -oE 'CUDA Version:[[:space:]]*[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+' | head -n1)
    ok "$(t "驱动可用" "Driver OK"): ${GPU_NAME:-GPU} | driver ${DRIVER_VER:-?} | CUDA ≤ ${SMI_CUDA:-?}"
  fi
}

#=============================================================================
# Phase 3 — NVIDIA driver installation (driver only, no CUDA Toolkit)
#=============================================================================
driver_install_ubuntu() {
  retry3 run $SUDO apt-get update
  retry3 run $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y ubuntu-drivers-common
  if ! run $SUDO ubuntu-drivers install; then
    local rec
    rec=$(ubuntu-drivers devices 2>/dev/null | awk '/recommended/{print $3; exit}')
    [[ -n $rec ]] && retry3 run $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$rec"
  fi
}

driver_install_debian() {
  if ! apt-cache policy nvidia-driver 2>/dev/null | grep -qE 'Candidate:.*[0-9]'; then
    err "$(t "Debian 需要启用 contrib non-free non-free-firmware 组件后才能安装 nvidia-driver。请编辑 /etc/apt/sources.list 追加这三个组件，然后重跑本脚本。" \
           "Debian needs the contrib, non-free and non-free-firmware components enabled to install nvidia-driver. Add them in /etc/apt/sources.list, then re-run this script.")"
    return 1
  fi
  retry3 run $SUDO apt-get update
  retry3 run $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-driver firmware-misc-nonfree
}

driver_install_fedora() {
  local rel; rel=$(rpm -E %fedora)
  run $SUDO dnf install -y "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${rel}.noarch.rpm" \
                           "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${rel}.noarch.rpm" || true
  retry3 run $SUDO dnf install -y akmod-nvidia
  info "$(t "akmod 需要几分钟在后台编译内核模块，编译完成前 nvidia-smi 不可用。" \
          "akmod compiles the kernel module in the background for a few minutes; nvidia-smi is unavailable until it finishes.")"
}

driver_install_rhel() {
  local rel; rel=$(rpm -E %rhel)
  run $SUDO dnf config-manager --add-repo \
    "https://developer.download.nvidia.com/compute/cuda/repos/rhel${rel}/x86_64/cuda-rhel${rel}.repo"
  retry3 run $SUDO dnf module install -y nvidia-driver:latest-dkms \
    || retry3 run $SUDO dnf install -y nvidia-open
}

driver_install_suse() {
  local repo="https://download.nvidia.com/opensuse/tumbleweed"
  [[ ${VERSION_ID:-} =~ ^[0-9]+\.[0-9]+$ ]] && repo="https://download.nvidia.com/opensuse/leap/${VERSION_ID}"
  run $SUDO zypper --non-interactive addrepo --refresh "$repo" nvidia || true
  retry3 run $SUDO zypper --non-interactive --gpg-auto-import-keys install-new-recommends --repo nvidia
}

driver_install_arch() {
  retry3 run $SUDO pacman -Sy --noconfirm --needed nvidia-open-dkms nvidia-utils \
    || retry3 run $SUDO pacman -S --noconfirm --needed nvidia-dkms nvidia-utils
}

print_driver_manual_help() {
  cat <<EOF
$(t "未能自动安装驱动。手动安装指引：" "Automatic driver installation unavailable. Manual pointers:")
  * Ubuntu : sudo ubuntu-drivers install
  * Debian : $(t "启用 non-free 后" "enable non-free, then") sudo apt install nvidia-driver
  * Fedora : $(t "启用 RPM Fusion 后" "enable RPM Fusion, then") sudo dnf install akmod-nvidia
  * RHEL/Rocky/Alma: NVIDIA cuda repo -> sudo dnf module install nvidia-driver:latest-dkms
  * openSUSE: sudo zypper install-new-recommends --repo nvidia
  * Arch   : sudo pacman -S nvidia-open-dkms nvidia-utils
  * $(t "官方文档" "Official docs"): https://www.nvidia.com/drivers
$(t "装好驱动并重启后，重跑本脚本即可自动切换到 GPU 版本。" \
   "After installing the driver and rebooting, re-run this script to switch to the GPU build automatically.")
EOF
}

phase_driver() {
  step 3 "$(t "NVIDIA 驱动" "NVIDIA driver")"

  if ((!GPU_PRESENT)) || ((DRIVER_OK)); then
    ok "$(t "无需安装驱动。" "No driver installation needed.")"; return
  fi
  if ((IS_WSL)); then
    info "$(t "WSL2：请在 Windows 侧安装 NVIDIA 官方驱动（GeForce/RTX 驱动即含 WSL 支持），Linux 侧无需也不应安装驱动。" \
            "WSL2: install the official NVIDIA driver on Windows (GeForce/RTX drivers include WSL support); never install a driver inside WSL.")"
    return
  fi
  if ((IN_CONTAINER)); then
    info "$(t "容器内无法安装驱动：请在宿主机安装驱动，并用 --gpus all 启动容器。" \
            "Cannot install a driver inside a container: install it on the host and start the container with --gpus all.")"
    return
  fi
  if ((!CAN_ROOT)); then
    warn "$(t "检测到 GPU 但无驱动，且当前无 root/sudo 权限，跳过驱动安装。请以 sudo bash setup.sh 重新运行。" \
            "GPU present but no driver, and no root/sudo available — skipping. Re-run with: sudo bash setup.sh")"
    print_driver_manual_help
    return
  fi

  echo
  info "$(t "检测到 NVIDIA GPU，但驱动未安装。" "An NVIDIA GPU was detected but no driver is installed.")"
  info "$(t "说明：只需安装驱动即可用 GPU —— PyTorch 等框架的 pip 包自带 CUDA 运行时，无需安装完整 CUDA Toolkit（nvcc 仅编译自定义算子时才需要）。" \
          "Note: only the driver is needed for GPU support — framework wheels bundle the CUDA runtime, so the full CUDA Toolkit is unnecessary (nvcc is only needed to compile custom ops).")"

  local do_install=false
  case $DRIVER_MODE in
    install) do_install=true ;;
    skip)    do_install=false ;;
    ask)     ask_yn "是否现在安装 NVIDIA 驱动？" "Install the NVIDIA driver now?" y && do_install=true || true ;;
  esac
  if [[ $do_install == false ]]; then
    warn "$(t "跳过驱动安装，将按 CPU 模式继续。" "Driver installation skipped; continuing in CPU mode.")"
    print_driver_manual_help
    return
  fi

  local rc=0
  case $DISTRO in
    ubuntu) driver_install_ubuntu || rc=$? ;;
    debian) driver_install_debian || rc=$? ;;
    fedora) driver_install_fedora || rc=$? ;;
    rhel)   driver_install_rhel   || rc=$? ;;
    suse)   driver_install_suse   || rc=$? ;;
    arch)   driver_install_arch   || rc=$? ;;
    *) warn "$(t "未识别的发行版，无法自动安装驱动。" "Unrecognised distro; cannot install the driver automatically.")"
       print_driver_manual_help; return ;;
  esac
  if ((rc != 0)); then
    warn "$(t "驱动安装失败，将按 CPU 模式继续。" "Driver installation failed; continuing in CPU mode.")"
    print_driver_manual_help
    return
  fi

  if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    warn "$(t "Secure Boot 已启用：DKMS 编译的 NVIDIA 模块需要 MOK 签名才能加载，重启时请按提示完成 MOK 注册，否则驱动无法生效。" \
            "Secure Boot is enabled: the DKMS-built NVIDIA module must be MOK-signed to load. Complete MOK enrollment at the next reboot or the driver will not work.")"
  fi

  # some installs work immediately once the module loads; try before demanding a reboot
  if ! $DRY_RUN; then
    $SUDO modprobe nvidia 2>/dev/null || true
    if driver_works nvidia-smi; then
      DRIVER_OK=1
      DRIVER_VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 | tr -d ' ')
      GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n1)
      SMI_CUDA=$(nvidia-smi 2>/dev/null | grep -oE 'CUDA Version:[[:space:]]*[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+' | head -n1)
      ok "$(t "驱动安装成功且已生效，无需重启。" "Driver installed and already working; no reboot needed.")"
      return
    fi
  fi

  echo
  echo -e "${C_BOLD}${C_YELLOW}$(t "驱动已安装，但需要重启才能生效。请重启后重新运行本脚本 —— 已完成的步骤会自动跳过，并自动切换到 GPU 版本。" \
    "The driver is installed but a reboot is required. Reboot, then re-run this script — completed steps are skipped and the GPU build is selected automatically.")${C_RESET}"
  if ask_yn "是否不重启、先以 CPU 模式装好环境（重启后重跑本脚本可切换 GPU 版）？" \
            "Continue now in CPU mode (re-run after reboot to switch to GPU)?" n; then
    warn "$(t "以 CPU 模式继续。" "Continuing in CPU mode.")"
  else
    info "$(t "请执行 sudo reboot，然后重跑本脚本。" "Run: sudo reboot — then re-run this script.")"
    exit 0
  fi
}

#=============================================================================
# Phase 4 — CUDA version -> PyTorch wheel index mapping
#=============================================================================
resolve_torch_index() {  # sets TORCH_INDEX_URL / TORCH_INDEX_FLAT for $CUDA_FLAVOR
  TORCH_INDEX_URL="$TORCH_INDEX_BASE/$CUDA_FLAVOR"
  TORCH_INDEX_FLAT=0
  if ((USE_CN)) && probe_url "$TORCH_INDEX_CN_BASE/$CUDA_FLAVOR/"; then
    TORCH_INDEX_URL="$TORCH_INDEX_CN_BASE/$CUDA_FLAVOR/"
    TORCH_INDEX_FLAT=1
    info "$(t "PyTorch wheel 使用阿里云镜像。" "Using the Aliyun mirror for PyTorch wheels.")"
  elif ((USE_CN)); then
    info "$(t "阿里云未镜像 ${CUDA_FLAVOR}，回退 PyTorch 官方源（下载可能较慢）。" \
            "Aliyun has no ${CUDA_FLAVOR} mirror; falling back to the official PyTorch index (may be slow).")"
  fi
}

phase_cuda_map() {
  step 4 "$(t "选择 CUDA 口味" "Selecting CUDA flavor")"

  if [[ $CUDA_CHOICE != auto ]]; then
    CUDA_FLAVOR=$CUDA_CHOICE
    info "$(t "使用 --cuda 指定的口味" "Using flavor from --cuda"): $CUDA_FLAVOR"
  elif ((!DRIVER_OK)); then
    CUDA_FLAVOR=cpu
    info "$(t "无可用 GPU 驱动，选择 CPU 版本。" "No working GPU driver; choosing the CPU build.")"
  else
    local major=${SMI_CUDA%%.*} minor=${SMI_CUDA#*.}
    major=${major:-0}; minor=${minor:-0}
    if (( major >= 13 )); then
      CUDA_FLAVOR=cu130
    elif (( major == 12 )); then
      CUDA_FLAVOR=cu126
    elif (( major == 11 && minor >= 8 )); then
      warn "$(t "驱动较旧（最高支持 CUDA ${SMI_CUDA}）。推荐升级驱动后使用 cu130/cu126。" \
              "Old driver (supports up to CUDA ${SMI_CUDA}). Upgrading the driver for cu130/cu126 is recommended.")"
      if ask_yn "是否安装旧版 PyTorch（${CU118_TORCH_SPEC}, cu118，最后支持该驱动的版本）？选 N 则装 CPU 版。" \
                "Install legacy PyTorch (${CU118_TORCH_SPEC}, cu118 — the last release for this driver)? N installs the CPU build." y; then
        CUDA_FLAVOR=cu118
      else
        CUDA_FLAVOR=cpu
      fi
    else
      warn "$(t "驱动过旧（CUDA ${SMI_CUDA} < 11.8），仅能安装 CPU 版本。强烈建议升级驱动。" \
              "Driver too old (CUDA ${SMI_CUDA} < 11.8); only the CPU build can be installed. Strongly consider upgrading.")"
      CUDA_FLAVOR=cpu
    fi
  fi

  resolve_torch_index
  case $FRAMEWORK in
    pytorch)    FLAVOR_LABEL="PyTorch-${CUDA_FLAVOR}" ;;
    tensorflow) [[ $CUDA_FLAVOR == cpu ]] && FLAVOR_LABEL="TF-CPU" || FLAVOR_LABEL="TF-GPU" ;;
    jax)        [[ $CUDA_FLAVOR == cpu ]] && FLAVOR_LABEL="JAX-CPU" || FLAVOR_LABEL="JAX-GPU" ;;
    none)       FLAVOR_LABEL="Base" ;;
  esac
  ok "$(t "CUDA 口味" "CUDA flavor"): $CUDA_FLAVOR  |  index: $TORCH_INDEX_URL"
}

#=============================================================================
# Framework menu (interactive unless --framework/--yes/non-TTY)
#=============================================================================
choose_framework() {
  if [[ $FRAMEWORK_SET == true || $ASSUME_YES == true || ! -t 0 ]]; then
    info "$(t "框架" "Framework"): $FRAMEWORK"
    return
  fi
  echo
  echo "$(t "请选择要安装的深度学习框架：" "Choose the deep learning framework to install:")"
  echo "  1) PyTorch   $(t "（默认，回车即选）" "(default — press Enter)")"
  echo "  2) TensorFlow"
  echo "  3) JAX"
  echo "  4) $(t "都不装，仅基础环境（uv + Python + Jupyter）" "None — base env only (uv + Python + Jupyter)")"
  local n
  read -rp "> " n || n=""
  case ${n:-1} in
    1) FRAMEWORK=pytorch ;;
    2) FRAMEWORK=tensorflow ;;
    3) FRAMEWORK=jax ;;
    4) FRAMEWORK=none ;;
    *) warn "$(t "无效选择，使用默认 PyTorch。" "Invalid choice; defaulting to PyTorch.")"; FRAMEWORK=pytorch ;;
  esac
  info "$(t "已选择框架" "Framework selected"): $FRAMEWORK"
}

#=============================================================================
# Phase 5 — uv + Python
#=============================================================================
phase_uv() {
  step 5 "$(t "安装 uv 与 Python ${PY_VER}" "Installing uv and Python ${PY_VER}")"

  if as_user bash -c 'command -v uv' >/dev/null 2>&1; then
    ok "$(t "uv 已安装" "uv already installed"): $(as_user uv --version 2>/dev/null || true)"
  else
    info "$(t "安装 uv..." "Installing uv...")"
    if $DRY_RUN; then
      echo "  [dry-run] curl -LsSf $UV_INSTALL_URL | sh"
    else
      local ok_install=0
      if ((USE_CN)); then
        as_user bash -c "curl -LsSf --retry 3 '$UV_INSTALL_CN_URL' | sh" && ok_install=1 || true
      fi
      if ((!ok_install)); then
        as_user bash -c "curl -LsSf --retry 3 '$UV_INSTALL_URL' | sh" && ok_install=1 || true
      fi
      if ((!ok_install)) && command -v pip3 >/dev/null 2>&1; then
        warn "$(t "安装脚本失败，回退 pip 安装 uv。" "Installer script failed; falling back to pip.")"
        local pip_args=(install --user uv)
        ((USE_CN)) && pip_args+=(-i "$PYPI_CN_INDEX")
        as_user pip3 "${pip_args[@]}" && ok_install=1 || true
      fi
      ((ok_install)) || { err "$(t "uv 安装失败，请检查网络后重试。" "Failed to install uv; check your network and retry.")"; exit 1; }
    fi
    ok "$(t "uv 安装完成" "uv installed")"
  fi

  if [[ ":$PATH:" != *":$REAL_HOME/.local/bin:"* ]]; then
    info "$(t "提示：请确保 ~/.local/bin 在 PATH 中（uv 安装脚本通常已写入 shell 配置）。" \
            "Note: make sure ~/.local/bin is on PATH (the uv installer usually updates your shell config).")"
  fi

  run as_user uv python install "$PY_VER"
  ok "$(t "Python ${PY_VER} 就绪" "Python ${PY_VER} ready")"
}

#=============================================================================
# Phase 6 — project initialisation (uv project layout)
#=============================================================================
write_pyproject() {
  local index_section=""
  if [[ $FRAMEWORK == pytorch ]]; then
    local fmt_line=""
    ((TORCH_INDEX_FLAT)) && fmt_line=$'\nformat = "flat"'
    index_section=$(cat <<EOT

[[tool.uv.index]]
name = "pytorch"
url = "${TORCH_INDEX_URL}"
explicit = true${fmt_line}

[tool.uv.sources]
torch = [{ index = "pytorch" }]
torchvision = [{ index = "pytorch" }]
torchaudio = [{ index = "pytorch" }]
EOT
)
  fi
  cat > "$TARGET_DIR/pyproject.toml" <<EOT
[project]
name = "${PROJECT_NAME}"
version = "0.1.0"
description = "Deep learning environment managed by uv (created by dl-script)"
requires-python = ">=${PY_VER}"
dependencies = []
${index_section}
EOT
  fix_owner "$TARGET_DIR/pyproject.toml"
}

write_example() {
  mkdir -p "$TARGET_DIR/projects/example"
  cat > "$TARGET_DIR/projects/example/hello.py" <<'EOT'
"""Minimal device check — run from anywhere inside the env dir: uv run projects/example/hello.py"""
import importlib.util
import platform

print(f"Python {platform.python_version()} on {platform.platform()}")

if importlib.util.find_spec("torch"):
    import torch
    print(f"PyTorch {torch.__version__} | CUDA build: {torch.version.cuda} | cuda available: {torch.cuda.is_available()}")
    if torch.cuda.is_available():
        print(f"GPU: {torch.cuda.get_device_name(0)}")

if importlib.util.find_spec("tensorflow"):
    import tensorflow as tf
    print(f"TensorFlow {tf.__version__} | GPUs: {tf.config.list_physical_devices('GPU')}")

if importlib.util.find_spec("jax"):
    import jax
    print(f"JAX {jax.__version__} | devices: {jax.devices()}")
EOT
  if [[ ! -f "$TARGET_DIR/.gitignore" ]]; then
    printf '.venv/\n__pycache__/\n*.log\n' > "$TARGET_DIR/.gitignore"
  fi
  fix_owner "$TARGET_DIR/projects" "$TARGET_DIR/.gitignore"
}

write_env_sh() {
  ((USE_CN)) || return 0
  cat > "$TARGET_DIR/env.sh" <<EOT
# China mirror settings for this environment (source this file, or append to ~/.bashrc)
export UV_DEFAULT_INDEX="$PYPI_CN_INDEX"
export UV_PYTHON_INSTALL_MIRROR="$UV_PY_MIRROR_CN"
export HF_ENDPOINT="$HF_ENDPOINT_CN"
EOT
  fix_owner "$TARGET_DIR/env.sh"
}

phase_project() {
  step 6 "$(t "初始化项目环境：${TARGET_DIR}" "Initialising project env: ${TARGET_DIR}")"

  if $DRY_RUN; then
    echo "  [dry-run] mkdir -p $TARGET_DIR && write pyproject.toml (.python-version, projects/example/, env.sh)"
    echo "  [dry-run] (cd $TARGET_DIR) uv python pin $PY_VER && uv sync"
    return
  fi

  as_user mkdir -p "$TARGET_DIR"

  if [[ -f "$TARGET_DIR/pyproject.toml" ]]; then
    ok "$(t "pyproject.toml 已存在，跳过生成。" "pyproject.toml exists; keeping it.")"
    if [[ $FRAMEWORK == pytorch ]] && ! grep -q "url = \"${TORCH_INDEX_URL}\"" "$TARGET_DIR/pyproject.toml"; then
      if grep -q '\[\[tool.uv.index\]\]' "$TARGET_DIR/pyproject.toml"; then
        if ask_yn "已有 pyproject 的 PyTorch index 与本次判定 (${TORCH_INDEX_URL}) 不一致，是否更新？" \
                  "The existing PyTorch index differs from the detected one (${TORCH_INDEX_URL}). Update it?" y; then
          sed -i "s|^url = \"[^\"]*\"|url = \"${TORCH_INDEX_URL}\"|" "$TARGET_DIR/pyproject.toml"
          ok "$(t "index 已更新。" "Index updated.")"
        fi
      else
        write_pyproject
        warn "$(t "原 pyproject 缺少 PyTorch index 配置，已重新生成（依赖列表会由 uv add 补回）。" \
                "Existing pyproject lacked the PyTorch index config; regenerated (deps are re-added by uv add).")"
      fi
    fi
  else
    write_pyproject
    ok "$(t "已生成 pyproject.toml" "pyproject.toml written")"
  fi

  write_example
  write_env_sh

  in_proj uv python pin "$PY_VER"
  in_proj uv sync
  fix_owner "$TARGET_DIR"
  ok "$(t "虚拟环境 .venv 就绪" ".venv ready")"
}

#=============================================================================
# Phase 7 — framework + Jupyter + kernel registration
#=============================================================================
phase_packages() {
  step 7 "$(t "安装框架与 Jupyter（写入 uv.lock，可复现）" "Installing framework & Jupyter (locked in uv.lock)")"

  case $FRAMEWORK in
    pytorch)
      if [[ $CUDA_FLAVOR == cu118 ]]; then
        in_proj uv add "$CU118_TORCH_SPEC" torchvision torchaudio
      else
        in_proj uv add torch torchvision torchaudio
      fi ;;
    tensorflow)
      if [[ $CUDA_FLAVOR == cpu ]]; then in_proj uv add tensorflow
      else in_proj uv add "tensorflow[and-cuda]"; fi ;;
    jax)
      case $CUDA_FLAVOR in
        cpu)   in_proj uv add jax ;;
        cu130) in_proj uv add "jax[cuda13]" ;;
        *)     if [[ $CUDA_FLAVOR == cu118 ]]; then
                 warn "$(t "JAX 已不支持 CUDA 11，安装 CPU 版。" "JAX no longer supports CUDA 11; installing the CPU build.")"
                 in_proj uv add jax
               else
                 in_proj uv add "jax[cuda12]"
               fi ;;
      esac ;;
    none) info "$(t "跳过框架安装。" "Skipping framework installation.")" ;;
  esac

  in_proj uv add jupyterlab ipykernel ipywidgets numpy pandas matplotlib

  # Jupyter kernel registration (idempotent)
  local disp="Python ${PY_VER} (${PROJECT_NAME}, ${FLAVOR_LABEL})"
  if ! $DRY_RUN && in_proj uv run jupyter kernelspec list 2>/dev/null | grep -qw "$PROJECT_NAME"; then
    info "$(t "Jupyter 内核已注册，刷新 display name。" "Jupyter kernel already registered; refreshing display name.")"
  fi
  in_proj uv run python -m ipykernel install --user --name "$PROJECT_NAME" --display-name "$disp"
  ok "$(t "Jupyter 内核已注册" "Jupyter kernel registered"): $disp"
}

#=============================================================================
# Phase 8 — verification (smoke tests; failures are warnings, not fatal)
#=============================================================================
phase_verify() {
  step 8 "$(t "安装后验证" "Post-install verification")"
  if $DRY_RUN; then echo "  [dry-run] uv run python <smoke tests>"; return; fi

  local vf="$TARGET_DIR/.dl_verify.py"
  {
    echo "import sys"
    case $FRAMEWORK in
      pytorch) cat <<'EOT'
import torch
print(f"torch {torch.__version__} | cuda build: {torch.version.cuda} | cuda available: {torch.cuda.is_available()}")
if torch.cuda.is_available():
    a = torch.rand(1024, 1024, device="cuda")
    print(f"GPU matmul OK: {(a @ a).sum().item():.2f} on {torch.cuda.get_device_name(0)}")
EOT
        if [[ $CUDA_FLAVOR != cpu ]]; then
          echo 'sys.exit(0 if torch.cuda.is_available() else 42)'
        fi ;;
      tensorflow) cat <<'EOT'
import tensorflow as tf
gpus = tf.config.list_physical_devices("GPU")
print(f"tensorflow {tf.__version__} | GPUs: {gpus}")
EOT
        [[ $CUDA_FLAVOR != cpu ]] && echo 'sys.exit(0 if gpus else 42)' ;;
      jax) cat <<'EOT'
import jax
print(f"jax {jax.__version__} | devices: {jax.devices()}")
EOT
        [[ $CUDA_FLAVOR != cpu ]] && echo 'sys.exit(0 if any(d.platform == "gpu" for d in jax.devices()) else 42)' ;;
      none) echo 'print(f"python {sys.version.split()[0]} OK")' ;;
    esac
  } > "$vf"
  fix_owner "$vf"

  local rc=0
  in_proj timeout 300 uv run python "$vf" || rc=$?
  rm -f "$vf"
  if ((rc == 42)); then
    warn "$(t "框架已安装，但未识别到 GPU。若刚装驱动请先重启；WSL 请确认 Windows 驱动已更新。" \
            "Framework installed but no GPU was visible. Reboot if the driver was just installed; on WSL update the Windows driver.")"
  elif ((rc != 0)); then
    warn "$(t "框架导入验证失败（退出码 ${rc}），请查看日志：${LOG_FILE}" \
            "Framework import check failed (exit ${rc}); see the log: ${LOG_FILE}")"
  else
    ok "$(t "框架验证通过" "Framework check passed")"
  fi

  if in_proj uv run jupyter kernelspec list 2>/dev/null | grep -qw "$PROJECT_NAME"; then
    ok "$(t "Jupyter 内核可见" "Jupyter kernel visible"): $PROJECT_NAME"
  else
    warn "$(t "未在 kernelspec 列表中找到内核 ${PROJECT_NAME}。" "Kernel ${PROJECT_NAME} not found in kernelspec list.")"
  fi
}

#=============================================================================
# Phase 9 — summary
#=============================================================================
phase_summary() {
  step 9 "$(t "完成" "Done")"

  echo
  echo -e "${C_GREEN}${C_BOLD}==============================================================${C_RESET}"
  echo -e "${C_GREEN}${C_BOLD} $(t "深度学习环境配置完成" "Deep learning environment ready") ${C_RESET}"
  echo -e "${C_GREEN}${C_BOLD}==============================================================${C_RESET}"
  echo -e "  $(t "环境目录" "Env dir")    : $TARGET_DIR"
  echo -e "  Python      : $PY_VER  (uv-managed, .venv)"
  echo -e "  $(t "框架" "Framework")     : $FRAMEWORK ($FLAVOR_LABEL)"
  if ((DRIVER_OK)); then
    echo -e "  GPU         : ${GPU_NAME:-?}  |  driver ${DRIVER_VER:-?}  |  CUDA ≤ ${SMI_CUDA:-?}"
  else
    echo -e "  GPU         : $(t "无 / 驱动不可用（CPU 模式）" "none / driver unavailable (CPU mode)")"
  fi
  echo -e "  Jupyter     : $(t "内核名" "kernel") '${PROJECT_NAME}' — \"Python ${PY_VER} (${PROJECT_NAME}, ${FLAVOR_LABEL})\""
  echo -e "  $(t "日志" "Log")        : $LOG_FILE"
  echo
  echo -e "${C_BOLD}$(t "使用速查：" "Quick start:")${C_RESET}"
  cat <<EOT
  cd $TARGET_DIR
  uv run projects/example/hello.py        # $(t "运行示例（推荐用 uv run，无需手动激活）" "run the example (uv run — no manual activation needed)")
  source .venv/bin/activate               # $(t "或者手动激活虚拟环境" "or activate the venv manually")
  uv add <package>                        # $(t "添加依赖（写入 pyproject + uv.lock）" "add a dependency (recorded in pyproject + uv.lock)")
  uv run jupyter lab --ip=0.0.0.0         # $(t "启动 JupyterLab，内核选择上面的内核名" "start JupyterLab; pick the kernel named above")

  $(t "新项目：在 ${TARGET_DIR}/projects/ 下建子文件夹，任意子目录内直接 uv run xxx.py 即自动使用本环境。" \
     "New projects: create subfolders under ${TARGET_DIR}/projects/ — 'uv run xxx.py' from any subfolder automatically uses this env.")
EOT

  if ((USE_CN)) && [[ -f "$TARGET_DIR/env.sh" ]]; then
    echo
    info "$(t "国内镜像变量已写入 ${TARGET_DIR}/env.sh（含 HF_ENDPOINT=hf-mirror.com）。" \
            "China mirror variables were written to ${TARGET_DIR}/env.sh (incl. HF_ENDPOINT=hf-mirror.com).")"
    if ask_yn "是否将其追加到 ~/.bashrc 使其永久生效？" "Append it to ~/.bashrc to make it permanent?" n; then
      if ! grep -q "dl-env/env.sh\|$TARGET_DIR/env.sh" "$REAL_HOME/.bashrc" 2>/dev/null; then
        echo "source \"$TARGET_DIR/env.sh\"" >> "$REAL_HOME/.bashrc"
        fix_owner "$REAL_HOME/.bashrc"
      fi
      ok "$(t "已写入 ~/.bashrc" "Appended to ~/.bashrc")"
    fi
  fi

  if ((${#WARNINGS[@]})); then
    echo
    echo -e "${C_YELLOW}${C_BOLD}$(t "以下警告需要留意：" "Warnings to review:")${C_RESET}"
    printf '  - %s\n' "${WARNINGS[@]}"
  fi
}

#=============================================================================
# main
#=============================================================================
main() {
  parse_args "$@"

  exec > >(tee -a "$LOG_FILE") 2>&1
  $VERBOSE && set -x

  echo -e "${C_BOLD}dl-script v${SCRIPT_VERSION}${C_RESET} — $(t "Linux 深度学习环境一键配置" "one-click DL environment setup for Linux")"
  $DRY_RUN && info "$(t "dry-run 模式：只打印命令，不做任何更改。" "dry-run: printing commands only, no changes are made.")"

  phase_preflight
  phase_gpu_detect
  phase_driver
  choose_framework
  phase_cuda_map
  phase_uv
  phase_project
  phase_packages
  phase_verify
  phase_summary
}

main "$@"
