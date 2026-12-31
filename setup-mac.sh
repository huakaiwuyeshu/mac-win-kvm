#!/usr/bin/env bash
# Mac + Windows 单屏软 KVM 一键部署脚本（Mac 服务端 v3.3 极简低占用 + 拔线重插自动拉回）
# 核心能力：
#   - Apple Silicon 默认编译安装 71KB 零常驻切屏工具 m1ddc v1.3.4（官方源码 SHA-256 校验），彻底免常驻 BetterDisplay；Intel 或 --ddc-tool betterdisplay 自动回退 BetterDisplay
#   - 默认以 launchd 无头模式托管 deskflow-core（com.macwinkvm.deskflow，ProcessType=Interactive），免常驻 Qt6 Deskflow GUI，并关闭 preventSleep 消除常驻防息屏锁
#   - 官方 SHA-256 + codesign 校验安装 Deskflow v1.27.0，非破坏性合并写入 Deskflow.conf，写前安全停服务、写后重启并自检
#   - 外接显示器优先绑定 UUID / 序列号，切屏脚本带前读、回读校验、重试、结构化日志与失败系统通知
#   - 安装并启动低开销 launchd 日志/热更新服务 (com.macwinkvm.logserver，ProcessType=Background + Nice=10，零 fork 私有网段监听 + 随机 Token 鉴权)
# 用法：
#   bash setup-mac.sh                           # 交互部署 / 更新（默认极简模式：m1ddc + launchd 无头核心）
#   bash setup-mac.sh --repair                  # 按已有 manifest 无交互修复配置与服务
#   bash setup-mac.sh --check                   # 统一健康检查（不修改系统）
#   bash setup-mac.sh --win-cmd                 # 打印 Windows 端免拷贝一键安装/热更新命令
#   bash setup-mac.sh --gui-mode                # 可选：改用 Deskflow GUI 窗口模式而非 launchd 无头模式
#   bash setup-mac.sh --ddc-tool betterdisplay  # 可选：强制使用 BetterDisplay 切屏（替代 m1ddc）
#   bash setup-mac.sh --dry-run                 # 预演将要执行的变更
#   bash setup-mac.sh --uninstall               # 卸载全部 launchd 服务与托管脚本（保留 App 与备份）

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DESKFLOW_VER="1.27.0"
M1DDC_VER="1.3.4"
M1DDC_URL="https://github.com/waydabber/m1ddc/archive/refs/tags/v${M1DDC_VER}.tar.gz"
M1DDC_SHA256="180f9d922fb41e5cf8334ab7902232110c4a31006094425393bbfbb7647d038b"
LOG_PORT_DEFAULT="24899"
LAUNCH_LABEL="com.macwinkvm.logserver"
PLIST_PATH="$HOME/Library/LaunchAgents/${LAUNCH_LABEL}.plist"
DF_LAUNCH_LABEL="com.macwinkvm.deskflow"
DF_PLIST_PATH="$HOME/Library/LaunchAgents/${DF_LAUNCH_LABEL}.plist"

DF_DIR="$HOME/Library/Deskflow"
BIN_DIR="${DF_DIR}/bin"
LOG_DIR="${DF_DIR}/logs"
STATE_DIR="${DF_DIR}/state"
BACKUP_DIR="${DF_DIR}/backups"
MANIFEST_PATH="${DF_DIR}/kvm-manifest.json"
BOOTSTRAP_PATH="${SCRIPT_DIR}/win-bootstrap.json"
SWITCH_SCRIPT="${DF_DIR}/switch-to-win.sh"
SWITCH_TO_MAC_SCRIPT="${DF_DIR}/switch-to-mac.sh"
ON_ENTER_MAC_SCRIPT="${DF_DIR}/on-enter-mac.sh"
FOCUS_STATE_FILE="${STATE_DIR}/focus.json"
SERVER_CONF="${DF_DIR}/deskflow-server.conf"
DESKFLOW_CONF="${DF_DIR}/Deskflow.conf"
INSTALLED_LOG_SERVER="${BIN_DIR}/mac-log-server.py"
M1DDC_BIN="${BIN_DIR}/m1ddc"

MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [ "${MACOS_MAJOR:-14}" -ge 26 ]; then
  BETTERDISPLAY_VER="5.4.2"
  BETTERDISPLAY_SHA256="b2589315a2d38751ec26c68cdc1ffec919c9fd0e3dc4ff5ee5de18f3594d34ba"
else
  BETTERDISPLAY_VER="4.3.7"
  BETTERDISPLAY_SHA256="be3ce2d57702156e1263e320a1868e6313818a78aa1b0b9ad4aee26d6e999928"
fi

ARCH="$(uname -m)"
if [ "$ARCH" = "arm64" ]; then
  DESKFLOW_DMG_URL="https://github.com/deskflow/deskflow/releases/download/v${DESKFLOW_VER}/deskflow-${DESKFLOW_VER}-macos-arm64.dmg"
  DESKFLOW_SHA256="dd21e79e566314394214906d3338c505d337af536fc580c022ee3fadffad0c97"
else
  DESKFLOW_DMG_URL="https://github.com/deskflow/deskflow/releases/download/v${DESKFLOW_VER}/deskflow-${DESKFLOW_VER}-macos-x86_64.dmg"
  DESKFLOW_SHA256="8aca3c77a1b16b9a3d6b8a380e5e38a0e6abf6d241bb32dcf3cf8b67abbff5d8"
fi
BETTERDISPLAY_DMG_URL="https://github.com/waydabber/BetterDisplay/releases/download/v${BETTERDISPLAY_VER}/BetterDisplay-v${BETTERDISPLAY_VER}.dmg"

MODE="install"
DRY_RUN=0
NON_INTERACTIVE=0
CLI_DDC_TOOL=""
CLI_CORE_MODE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) MODE="check" ;;
    --repair) MODE="repair"; NON_INTERACTIVE=1 ;;
    --win-cmd) MODE="wincmd" ;;
    --uninstall) MODE="uninstall" ;;
    --dry-run) DRY_RUN=1 ;;
    --non-interactive|-y) NON_INTERACTIVE=1 ;;
    --gui-mode) CLI_CORE_MODE="gui" ;;
    --headless) CLI_CORE_MODE="launchd" ;;
    --ddc-tool)
      shift
      if [ "$#" -eq 0 ]; then
        echo "[ERR] --ddc-tool 需要参数: m1ddc 或 betterdisplay" >&2
        exit 2
      fi
      CLI_DDC_TOOL="$1"
      ;;
    --ddc-tool=*)
      CLI_DDC_TOOL="${1#*=}"
      ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    *)
      echo "[ERR] 未知参数: $1 (支持 --check / --repair / --win-cmd / --gui-mode / --headless / --ddc-tool m1ddc|betterdisplay / --dry-run / --uninstall / --non-interactive)" >&2
      exit 2
      ;;
  esac
  shift
done

if [ -n "$CLI_DDC_TOOL" ] && [ "$CLI_DDC_TOOL" != "m1ddc" ] && [ "$CLI_DDC_TOOL" != "betterdisplay" ]; then
  echo "[ERR] --ddc-tool 仅支持 m1ddc 或 betterdisplay，收到: $CLI_DDC_TOOL" >&2
  exit 2
fi

C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_RED="\033[31m"
C_CYAN="\033[36m"
C_BOLD="\033[1m"
C_RESET="\033[0m"

WARNINGS=()
FAILURES=()

info() { printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[OK]${C_RESET}   %s\n" "$*"; }
warn() { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; WARNINGS+=("$*"); }
fail() { printf "${C_RED}[FAIL]${C_RESET} %s\n" "$*"; FAILURES+=("$*"); }

# 预检 python3（必需：用于安全 INI 合并、manifest 与日志服务）
PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
if [ -z "$PYTHON_BIN" ] && [ -x /usr/bin/python3 ]; then
  PYTHON_BIN="/usr/bin/python3"
fi
if [ -z "$PYTHON_BIN" ] || ! "$PYTHON_BIN" -c 'import sys; assert sys.version_info >= (3, 8)' >/dev/null 2>&1; then
  echo "[FAIL] 未找到可用的 Python 3.8+（可运行 xcode-select --install 或 brew install python3）" >&2
  exit 1
fi

validate_computer_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]]
}

validate_vcp() {
  [[ "$1" =~ ^[0-9]{1,3}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 255 ]
}

validate_port() {
  [[ "$1" =~ ^[0-9]{4,5}$ ]] && [ "$1" -ge 1024 ] && [ "$1" -le 65535 ]
}

is_real_lan_ip() {
  local ip="$1"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [[ "$ip" =~ ^127\. ]] && return 1
  [[ "$ip" =~ ^169\.254\. ]] && return 1
  [[ "$ip" =~ ^198\.1[89]\. ]] && return 1
  return 0
}

detect_mac_lan_ip() {
  local def_if ip
  def_if="$(route -n get default 2>/dev/null | awk '/interface:/ {print $2; exit}' || true)"
  if [ -n "$def_if" ] && [[ "$def_if" != utun* ]]; then
    ip="$(ipconfig getifaddr "$def_if" 2>/dev/null || true)"
    if [ -n "$ip" ] && is_real_lan_ip "$ip"; then
      printf "%s" "$ip"
      return 0
    fi
  fi
  for def_if in en0 en1 en2 en3 en4 en5 en6 en7; do
    ip="$(ipconfig getifaddr "$def_if" 2>/dev/null || true)"
    if [ -n "$ip" ] && is_real_lan_ip "$ip"; then
      printf "%s" "$ip"
      return 0
    fi
  done
  ifconfig | awk '/inet / && $2 !~ /^127\./ && $2 !~ /^169\.254\./ && $2 !~ /^198\.1[89]\./ {print $2; exit}' || true
}

reload_launch_agent() {
  local label="$1" plist="$2"
  if launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1; then
    launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
    for _ in 1 2 3 4 5 6; do
      launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1 || break
      sleep 0.5
    done
  fi
  launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null || launchctl kickstart -k "gui/$(id -u)/${label}" >/dev/null 2>&1
  launchctl kickstart -k "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
}

unload_launch_agent() {
  local label="$1" plist="$2"
  if launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1; then
    launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
    for _ in 1 2 3 4 5 6; do
      launchctl print "gui/$(id -u)/${label}" >/dev/null 2>&1 || break
      sleep 0.5
    done
  fi
  rm -f "$plist"
}

ensure_login_item() {
  local app_name="$1"
  local app_path="/Applications/${app_name}.app"
  [ -d "$app_path" ] || return 0
  local existing
  existing="$(osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null || true)"
  if printf '%s' "$existing" | grep -qw "$app_name"; then
    ok "macOS 登录自启项已存在: ${app_name}"
    return 0
  fi
  if osascript -e "tell application \"System Events\" to make login item at end with properties {path:\"${app_path}\", hidden:true}" >/dev/null 2>&1; then
    ok "已添加 macOS 登录自启项: ${app_name}（静默启动）"
  else
    warn "未能自动添加 ${app_name} 登录自启项（可在 系统设置 -> 通用 -> 登录项 手动添加）"
  fi
}

remove_login_item() {
  local app_name="$1"
  local existing
  existing="$(osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null || true)"
  if printf '%s' "$existing" | grep -qw "$app_name"; then
    if osascript -e "tell application \"System Events\" to delete login item \"${app_name}\"" >/dev/null 2>&1; then
      ok "已从 macOS 登录自启项移除: ${app_name}（极简零常驻模式无需启动）"
    else
      warn "未能自动移除 ${app_name} 登录项（请在 系统设置 -> 通用 -> 登录项 手动取消）"
    fi
  fi
}

read_manifest_field() {
  local key="$1"
  local default_val="${2:-}"
  if [ ! -f "$MANIFEST_PATH" ]; then
    printf "%s" "$default_val"
    return 0
  fi
  "$PYTHON_BIN" - "$MANIFEST_PATH" "$key" "$default_val" <<'PY'
import json, sys
p, k, d = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    data = json.load(open(p, encoding="utf-8"))
    v = data.get(k, d)
    print("" if v is None else v, end="")
except Exception:
    print(d, end="")
PY
}

get_mac_tls_fingerprint() {
  local pem="${DF_DIR}/tls/deskflow.pem"
  if [ ! -f "$pem" ]; then
    return 0
  fi
  local hex
  hex="$(openssl x509 -in "$pem" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//' | tr -d ':' | tr '[:upper:]' '[:lower:]' || true)"
  if [[ "$hex" =~ ^[0-9a-f]{64}$ ]]; then
    printf "v2:sha256:%s" "$hex"
  fi
}

detect_external_display_json() {
  # 优先用零常驻 m1ddc 探测外接显示器（无需 BetterDisplay 后台进程）
  if [ -x "$M1DDC_BIN" ]; then
    local raw_m1 parsed_m1
    raw_m1="$("$M1DDC_BIN" display list detailed 2>/dev/null || true)"
    if [ -n "$raw_m1" ]; then
      parsed_m1="$("$PYTHON_BIN" - "$raw_m1" <<'PY'
import json, re, sys
raw = sys.argv[1]
blocks = []
cur = None
for line in raw.splitlines():
    if re.match(r"^\[\d+\]\s+", line):
        if cur:
            blocks.append(cur)
        cur = {"header": line.strip()}
    elif cur is not None and line.strip().startswith("- ") and ":" in line:
        k, v = line.strip()[2:].split(":", 1)
        cur[k.strip()] = v.strip()
if cur:
    blocks.append(cur)

def clean(v):
    return "" if (not v or v == "(null)") else v

# 优先匹配明确非内建屏（IO Location 非 /disp0@ 且名称非 Color LCD / Unknown Display）
candidates = []
for b in blocks:
    io_loc = b.get("IO Location", "")
    prod = clean(b.get("Product name", ""))
    if "/disp0@" in io_loc:
        continue
    if prod in ("Color LCD",):
        continue
    candidates.append((0 if prod not in ("", "Unknown Display") else 1, b))

candidates.sort(key=lambda x: x[0])
if candidates:
    b = candidates[0][1]
    out = {
        "uuid": clean(b.get("System UUID", "")),
        "serial": clean(b.get("AN Serial", "")),
        "productName": clean(b.get("Product name", "")),
        "displayID": clean(b.get("Display ID", "")),
        "name": clean(b.get("Product name", "")),
    }
    print(json.dumps(out, ensure_ascii=False))
else:
    print("{}")
PY
)"
      if [ -n "$parsed_m1" ] && [ "$parsed_m1" != "{}" ]; then
        printf "%s" "$parsed_m1"
        return 0
      fi
    fi
  fi

  local bd="/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
  if [ ! -x "$bd" ]; then
    printf "{}"
    return 0
  fi
  local raw
  raw="$("$bd" get -identifiers 2>/dev/null || true)"
  if [ -z "$raw" ]; then
    printf "{}"
    return 0
  fi
  "$PYTHON_BIN" - "$raw" <<'PY'
import json, sys
raw = sys.argv[1].strip()
if not raw:
    print("{}")
    raise SystemExit(0)
try:
    items = json.loads("[" + raw + "]") if not raw.startswith("[") else json.loads(raw)
except Exception:
    print("{}")
    raise SystemExit(0)
for d in items:
    if d.get("deviceType") == "Display" and d.get("originalName") != "Color LCD":
        out = {
            "uuid": str(d.get("UUID", "") or ""),
            "serial": str(d.get("alphanumericSerial", "") or d.get("serial", "") or ""),
            "productName": str(d.get("productName", "") or d.get("originalName", "") or ""),
            "displayID": str(d.get("displayID", "") or ""),
            "name": str(d.get("name", "") or ""),
        }
        print(json.dumps(out, ensure_ascii=False))
        raise SystemExit(0)
print("{}")
PY
}

backup_file_if_exists() {
  local src="$1"
  if [ ! -f "$src" ]; then
    return 0
  fi
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR" || true
  local base rand_hex dst
  base="$(basename "$src")"
  rand_hex="$("$PYTHON_BIN" -c 'import secrets; print(secrets.token_hex(3))')"
  dst="${BACKUP_DIR}/${base}.bak.$(date +%Y%m%d%H%M%S)-$$-${rand_hex}"
  cp -p "$src" "$dst"
  ok "已备份 ${base} -> ${dst}"
}

run_health_check() {
  printf "\n${C_BOLD}=========================================================${C_RESET}\n"
  printf "${C_BOLD}   Mac + Win 单屏软 KVM 健康检查（Mac 端）               ${C_RESET}\n"
  printf "${C_BOLD}=========================================================${C_RESET}\n"

  local bd="/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
  local df_app="/Applications/Deskflow.app"
  local log_port
  log_port="$(read_manifest_field log_port "$LOG_PORT_DEFAULT")"
  local ddc_tool
  ddc_tool="$(read_manifest_field ddc_tool "")"
  if [ -z "$ddc_tool" ]; then
    if [ -x "$M1DDC_BIN" ]; then ddc_tool="m1ddc"; else ddc_tool="betterdisplay"; fi
  fi
  local core_mode
  core_mode="$(read_manifest_field core_mode "")"
  if [ -z "$core_mode" ]; then
    if [ -f "$DF_PLIST_PATH" ]; then core_mode="launchd"; else core_mode="gui"; fi
  fi
  local mac_ip
  mac_ip="$(detect_mac_lan_ip)"
  local mac_name
  mac_name="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"

  info "本机名称: ${mac_name} (${mac_name}.local) | 默认局域网 IP: ${mac_ip:-未检测到}"
  info "运行架构: DDC=${ddc_tool} | Deskflow核心=${core_mode}"

  if [ "$ddc_tool" = "m1ddc" ]; then
    if [ -x "$M1DDC_BIN" ]; then
      ok "轻量零常驻切屏工具 m1ddc 已就绪: ${M1DDC_BIN}"
    else
      fail "配置为 m1ddc 模式，但未找到可执行文件: ${M1DDC_BIN}"
    fi
    if pgrep -x "BetterDisplay" >/dev/null 2>&1; then
      info "提示: BetterDisplay 仍在后台运行（如不用其虚拟屏/亮度功能可手动退出以节省约 80MB 内存）"
    fi
  else
    if [ -x "$bd" ]; then
      ok "BetterDisplay 已安装"
    else
      fail "BetterDisplay 未安装: /Applications/BetterDisplay.app"
    fi
  fi

  if [ -d "$df_app" ]; then
    ok "Deskflow 已安装"
  else
    fail "Deskflow 未安装: /Applications/Deskflow.app"
  fi

  if [ "$core_mode" = "launchd" ]; then
    if launchctl print "gui/$(id -u)/${DF_LAUNCH_LABEL}" >/dev/null 2>&1; then
      ok "launchd 无头键鼠核心 (${DF_LAUNCH_LABEL}) 已加载"
    else
      fail "launchd 无头键鼠核心 (${DF_LAUNCH_LABEL}) 未加载（运行 bash setup-mac.sh --repair 可修复）"
    fi
  fi

  if pgrep -x "deskflow-core" >/dev/null 2>&1; then
    local core_pid core_mem
    core_pid="$(pgrep -x deskflow-core | head -n 1)"
    core_mem="$(top -l 1 -pid "$core_pid" -stats pid,mem 2>/dev/null | awk -v p="$core_pid" '$1 == p {print $2; exit}' || true)"
    if [ -z "$core_mem" ]; then
      local core_rss_kb
      core_rss_kb="$(ps -o rss= -p "$core_pid" 2>/dev/null | tr -d ' ' || echo 0)"
      core_mem="$(( (core_rss_kb + 512) / 1024 ))M"
    fi
    ok "deskflow-core 正在运行 (PID: ${core_pid}, 物理内存约 ${core_mem})"
  else
    warn "deskflow-core 当前未运行（请确认已授权辅助功能/输入监控，或运行 bash setup-mac.sh --repair）"
  fi

  if lsof -nP -iTCP:24800 -sTCP:LISTEN >/dev/null 2>&1; then
    ok "Deskflow 24800 端口监听正常"
    local est
    est="$(lsof -nP -iTCP:24800 -sTCP:ESTABLISHED 2>/dev/null | tail -n +2 || true)"
    if [ -n "$est" ]; then
      ok "已检测到 Windows 客户端 TCP 连接"
    else
      info "24800 端口当前无已建立客户端连接（Windows 未开机或未连入时属正常）"
    fi
  else
    warn "24800 端口未处于 LISTEN 状态"
  fi

  if pmset -g assertions 2>/dev/null | grep -i "deskflow-core" | grep -q "PreventUserIdleDisplaySleep"; then
    warn "deskflow-core 持有 PreventUserIdleDisplaySleep 防息屏锁（运行 bash setup-mac.sh --repair 可关闭 preventSleep）"
  else
    ok "电源锁检查通过：deskflow-core 未阻止显示器息屏"
  fi

  local fp
  fp="$(get_mac_tls_fingerprint)"
  if [ -n "$fp" ]; then
    ok "Mac TLS 证书指纹: ${fp}"
  else
    warn "尚未找到 ${DF_DIR}/tls/deskflow.pem（首次启动 Deskflow 后会自动生成）"
  fi

  if launchctl print "gui/$(id -u)/${LAUNCH_LABEL}" >/dev/null 2>&1; then
    if curl -fsS --max-time 3 "http://127.0.0.1:${log_port}/health" >/dev/null 2>&1; then
      ok "launchd 日志/热更新服务 (${LAUNCH_LABEL}) 运行正常，http://127.0.0.1:${log_port}/health OK"
    else
      fail "launchd 任务已加载，但 http://127.0.0.1:${log_port}/health 无响应"
    fi
  else
    warn "launchd 日志/热更新服务 (${LAUNCH_LABEL}) 未加载"
  fi

  local ext_json
  ext_json="$(detect_external_display_json)"
  if [ "$ext_json" != "{}" ]; then
    ok "检测到外接显示器: ${ext_json}"
    local ext_uuid cur_vcp
    ext_uuid="$("$PYTHON_BIN" -c 'import json,sys; print(json.loads(sys.argv[1]).get("uuid",""))' "$ext_json")"
    if [ "$ddc_tool" = "m1ddc" ] && [ -x "$M1DDC_BIN" ]; then
      if [ -n "$ext_uuid" ]; then
        cur_vcp="$("$M1DDC_BIN" display "uuid=${ext_uuid}" get input 2>/dev/null | tr -d '[:space:]' || true)"
      else
        cur_vcp="$("$M1DDC_BIN" get input 2>/dev/null | tr -d '[:space:]' || true)"
      fi
      info "当前外接显示器 VCP 0x60 读数 (m1ddc): ${cur_vcp:-读取失败（请检查显示器 DDC/CI 开关）}"
    elif [ -x "$bd" ] && [ -n "$ext_uuid" ]; then
      cur_vcp="$("$bd" get -UUID="$ext_uuid" -vcp=inputSelect -ddc 2>/dev/null || true)"
      info "当前外接显示器 VCP 0x60 读数 (BetterDisplay): ${cur_vcp:-读取失败（请检查显示器 DDC/CI 开关）}"
    fi
  else
    info "当前未连接外接显示器（仅内建屏幕）"
  fi

  if [ -f "$MANIFEST_PATH" ]; then
    ok "统一清单存在: ${MANIFEST_PATH}"
  else
    warn "未找到统一清单: ${MANIFEST_PATH}"
  fi

  if [ -x "$SWITCH_TO_MAC_SCRIPT" ] && [ -x "$ON_ENTER_MAC_SCRIPT" ]; then
    local cur_focus
    cur_focus="$("$PYTHON_BIN" -c 'import json,pathlib; p=pathlib.Path(r"'"$FOCUS_STATE_FILE"'"); print(json.loads(p.read_text()).get("focus","mac") if p.exists() else "mac")' 2>/dev/null || echo "mac")"
    ok "外接屏重插自动拉回与焦点跟踪已就绪 (当前焦点: ${cur_focus})"
  else
    warn "外接屏重插自动拉回脚本尚未部署（运行 bash setup-mac.sh --repair 可补齐）"
  fi

  local login_items
  login_items="$(osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null || true)"
  if [ "$ddc_tool" = "betterdisplay" ]; then
    if printf '%s' "$login_items" | grep -qw "BetterDisplay"; then
      ok "macOS 登录自启项已包含: BetterDisplay"
    else
      warn "macOS 登录自启项缺少: BetterDisplay（运行 bash setup-mac.sh --repair 可自动补齐）"
    fi
  fi
  if [ "$core_mode" = "gui" ]; then
    if printf '%s' "$login_items" | grep -qw "Deskflow"; then
      ok "macOS 登录自启项已包含: Deskflow"
    else
      warn "macOS 登录自启项缺少: Deskflow（运行 bash setup-mac.sh --repair 可自动补齐）"
    fi
  else
    ok "极简零常驻自启就绪：核心与热更新服务均由 launchd 托管（免 GUI 登录项常驻）"
  fi

  printf "\n检查汇总：失败 %d 项，警告 %d 项。\n" "${#FAILURES[@]}" "${#WARNINGS[@]}"
  [ "${#FAILURES[@]}" -eq 0 ]
}

run_uninstall() {
  info "开始卸载 Mac 端托管组件（不会删除 Deskflow.app / BetterDisplay.app 及配置备份）..."
  if [ "$DRY_RUN" -eq 1 ]; then
    info "[DRY-RUN] 将停止并删除 ${PLIST_PATH} 与 ${DF_PLIST_PATH}"
    info "[DRY-RUN] 将删除 ${INSTALLED_LOG_SERVER}, ${M1DDC_BIN}, ${SWITCH_SCRIPT}, ${MANIFEST_PATH}, ${BOOTSTRAP_PATH}"
    exit 0
  fi
  unload_launch_agent "$LAUNCH_LABEL" "$PLIST_PATH"
  unload_launch_agent "$DF_LAUNCH_LABEL" "$DF_PLIST_PATH"
  rm -f "$INSTALLED_LOG_SERVER" "$M1DDC_BIN" "$SWITCH_SCRIPT" "$SWITCH_TO_MAC_SCRIPT" "$ON_ENTER_MAC_SCRIPT" "$FOCUS_STATE_FILE" "$MANIFEST_PATH" "$BOOTSTRAP_PATH"
  if [ -f "$DESKFLOW_CONF" ]; then
    backup_file_if_exists "$DESKFLOW_CONF"
    "$PYTHON_BIN" - "$DESKFLOW_CONF" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
lines = p.read_text(encoding="utf-8", errors="ignore").splitlines()
out = [l for l in lines if not l.startswith(("enableExitCommand=", "exitCommand=", "enableEnterCommand=", "enterCommand="))]
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
  fi
  ok "Mac 端托管组件卸载完成。"
  exit 0
}

print_win_bootstrap_cmd() {
  if [ ! -f "$MANIFEST_PATH" ]; then
    echo "[FAIL] 未找到 ${MANIFEST_PATH}，请先运行 bash setup-mac.sh 完成 Mac 端部署。" >&2
    exit 1
  fi
  local ip port token
  ip="$(detect_mac_lan_ip)"
  [ -z "$ip" ] && ip="$(read_manifest_field mac_ip "")"
  port="$(read_manifest_field log_port "$LOG_PORT_DEFAULT")"
  token="$(read_manifest_field log_token "")"
  if [ -z "$ip" ] || [ -z "$token" ]; then
    echo "[FAIL] manifest 中缺少 mac_ip 或 log_token，请先运行 bash setup-mac.sh --repair。" >&2
    exit 1
  fi
  local cmd
  cmd="\$h='${ip}';\$p=${port};\$t='${token}';\$f=\"\$env:TEMP\\kvm-up.ps1\";iwr \"http://\${h}:\${p}/bundle/file/win-templates/update-from-mac.ps1\" -Headers @{'X-KVM-Token'=\$t} -OutFile \$f -UseBasicParsing;powershell -NoProfile -ExecutionPolicy Bypass -File \$f -MacHost \$h -Port \$p -Token \$t -Force"
  printf "\n在 Windows PowerShell（普通或管理员均可）粘贴以下一行，即可免拷贝拉取并部署最新版：\n\n%s\n\n" "$cmd"
  printf "（装完后桌面会生成【一键热更新-KVM.bat】，以后更新只需双击它，再也不用拷贝或粘贴命令）\n"
}

if [ "$MODE" = "check" ]; then
  run_health_check
  exit $?
elif [ "$MODE" = "wincmd" ]; then
  print_win_bootstrap_cmd
  exit 0
elif [ "$MODE" = "uninstall" ]; then
  run_uninstall
fi

MAC_NAME="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
if ! validate_computer_name "$MAC_NAME"; then
  MAC_NAME="$(printf '%s' "$MAC_NAME" | tr -cd 'A-Za-z0-9._-' | cut -c1-63)"
  MAC_NAME="${MAC_NAME:-mac-host}"
fi
MAC_IP="$(detect_mac_lan_ip)"
MAC_MDNS="${MAC_NAME}.local"

PREV_WIN_NAME="$(read_manifest_field win_name "win-pc")"
PREV_WIN_DDC="$(read_manifest_field win_ddc "15")"
PREV_MAC_DDC="$(read_manifest_field mac_ddc "17")"
PREV_LOG_PORT="$(read_manifest_field log_port "$LOG_PORT_DEFAULT")"
PREV_LOG_TOKEN="$(read_manifest_field log_token "")"
PREV_DISP_UUID="$(read_manifest_field display_uuid "")"
PREV_DISP_SERIAL="$(read_manifest_field display_serial "")"
PREV_DISP_PRODUCT="$(read_manifest_field display_product "")"
PREV_DDC_TOOL="$(read_manifest_field ddc_tool "")"
PREV_CORE_MODE="$(read_manifest_field core_mode "")"

# 决定 DDC 切屏工具：Apple Silicon 优先零常驻 m1ddc（若无编译工具且未安装则自动回退 BetterDisplay），Intel 使用 BetterDisplay
if [ -n "$CLI_DDC_TOOL" ]; then
  DDC_TOOL="$CLI_DDC_TOOL"
elif [ -n "$PREV_DDC_TOOL" ] && [ "$MODE" = "repair" ]; then
  DDC_TOOL="$PREV_DDC_TOOL"
elif [ "$ARCH" = "arm64" ] && { [ -x "$M1DDC_BIN" ] || { command -v clang >/dev/null 2>&1 && command -v make >/dev/null 2>&1; }; }; then
  DDC_TOOL="m1ddc"
else
  DDC_TOOL="betterdisplay"
fi

if [ "$DDC_TOOL" = "m1ddc" ] && [ "$ARCH" != "arm64" ]; then
  warn "m1ddc 仅支持 Apple Silicon (arm64)，当前架构 ${ARCH} 自动切换为 BetterDisplay。"
  DDC_TOOL="betterdisplay"
fi

# 决定 Deskflow 运行模式：默认 launchd 无头模式（免 Qt6 GUI 常驻），支持 --gui-mode 切换回窗口模式
if [ -n "$CLI_CORE_MODE" ]; then
  CORE_MODE="$CLI_CORE_MODE"
elif [ -n "$PREV_CORE_MODE" ] && [ "$MODE" = "repair" ]; then
  CORE_MODE="$PREV_CORE_MODE"
else
  CORE_MODE="launchd"
fi

printf "\n${C_BOLD}=========================================================${C_RESET}\n"
printf "${C_BOLD}   Mac + Win 单屏软 KVM 一键部署（Mac 服务端 v3.3）      ${C_RESET}\n"
printf "${C_BOLD}=========================================================${C_RESET}\n"
printf "检测到本机信息：\n"
printf "  • Mac 架构    : %s (macOS %s)\n" "$ARCH" "$(sw_vers -productVersion)"
printf "  • 切屏引擎    : %s\n" "$( [ "$DDC_TOOL" = "m1ddc" ] && echo "m1ddc v${M1DDC_VER}（71KB 零常驻，~140ms 切屏）" || echo "BetterDisplay v${BETTERDISPLAY_VER}" )"
printf "  • Deskflow模式: %s\n" "$( [ "$CORE_MODE" = "launchd" ] && echo "launchd 无头核心（免 Qt GUI 常驻，关闭防息屏锁）" || echo "Deskflow.app GUI 窗口模式" )"
printf "  • Mac 名称    : %s (mDNS: %s)\n" "$MAC_NAME" "$MAC_MDNS"
printf "  • 默认局域网IP: %s\n" "${MAC_IP:-未检测到（请连好 Wi-Fi/网线）}"
printf "  • Python 3    : %s\n" "$PYTHON_BIN"
[ "$DRY_RUN" -eq 1 ] && printf "  • 运行模式    : ${C_YELLOW}DRY-RUN（仅预演，不落盘）${C_RESET}\n"
printf "\n"

if [ "$NON_INTERACTIVE" -eq 1 ]; then
  WIN_NAME="${KVM_WIN_NAME:-$PREV_WIN_NAME}"
  WIN_DDC="${KVM_WIN_DDC:-$PREV_WIN_DDC}"
  MAC_DDC="${KVM_MAC_DDC:-$PREV_MAC_DDC}"
  LOG_PORT="${KVM_LOG_PORT:-$PREV_LOG_PORT}"
else
  while true; do
    read -r -p "1) Windows 电脑名称（直接回车默认 ${PREV_WIN_NAME}，仅限字母/数字/._-）: " WIN_NAME
    WIN_NAME="${WIN_NAME:-$PREV_WIN_NAME}"
    if validate_computer_name "$WIN_NAME"; then
      break
    fi
    warn "名称格式不合法，必须以字母或数字开头，仅允许 A-Z a-z 0-9 . _ -（最多 63 字符）。"
  done

  printf "\n2) Windows 主机插在显示器的哪个视频口？（用于 Mac -> Win 切屏）\n"
  printf "   [1] DP 1    (15)\n"
  printf "   [2] DP 2    (16)\n"
  printf "   [3] HDMI 1  (17)\n"
  printf "   [4] HDMI 2  (18)\n"
  printf "   [5] USB-C   (27)\n"
  printf "   [6] 手动输入自定义编号（当前默认: %s）\n" "$PREV_WIN_DDC"
  read -r -p "请选择 [1-6，直接回车保留 ${PREV_WIN_DDC}]: " PORT_CHOICE
  case "${PORT_CHOICE:-}" in
    "") WIN_DDC="$PREV_WIN_DDC" ;;
    1) WIN_DDC="15" ;;
    2) WIN_DDC="16" ;;
    3) WIN_DDC="17" ;;
    4) WIN_DDC="18" ;;
    5) WIN_DDC="27" ;;
    6)
      while true; do
        read -r -p "请输入 Windows 接口的 VCP 60 编号 (1-255，默认 ${PREV_WIN_DDC}): " WIN_DDC
        WIN_DDC="${WIN_DDC:-$PREV_WIN_DDC}"
        validate_vcp "$WIN_DDC" && break
        warn "请输入 1-255 之间的整数。"
      done
      ;;
    *) WIN_DDC="$PREV_WIN_DDC" ;;
  esac

  printf "\n3) Mac 插在显示器的哪个视频口？（写入 Win 引导配置，用于 Win -> Mac 切屏）\n"
  printf "   [1] HDMI 1  (17)\n"
  printf "   [2] HDMI 2  (18)\n"
  printf "   [3] USB-C   (27)\n"
  printf "   [4] DP 1    (15)\n"
  printf "   [5] DP 2    (16)\n"
  printf "   [6] 手动输入自定义编号（当前默认: %s）\n" "$PREV_MAC_DDC"
  read -r -p "请选择 [1-6，直接回车保留 ${PREV_MAC_DDC}]: " MAC_PORT_CHOICE
  case "${MAC_PORT_CHOICE:-}" in
    "") MAC_DDC="$PREV_MAC_DDC" ;;
    1) MAC_DDC="17" ;;
    2) MAC_DDC="18" ;;
    3) MAC_DDC="27" ;;
    4) MAC_DDC="15" ;;
    5) MAC_DDC="16" ;;
    6)
      while true; do
        read -r -p "请输入 Mac 接口的 VCP 60 编号 (1-255，默认 ${PREV_MAC_DDC}): " MAC_DDC
        MAC_DDC="${MAC_DDC:-$PREV_MAC_DDC}"
        validate_vcp "$MAC_DDC" && break
        warn "请输入 1-255 之间的整数。"
      done
      ;;
    *) MAC_DDC="$PREV_MAC_DDC" ;;
  esac
  LOG_PORT="$PREV_LOG_PORT"
fi

if ! validate_computer_name "$WIN_NAME"; then
  echo "[FAIL] WIN_NAME 不合法: $WIN_NAME" >&2; exit 1
fi
if ! validate_vcp "$WIN_DDC" || ! validate_vcp "$MAC_DDC"; then
  echo "[FAIL] VCP 编号必须在 1..255 之间 (WIN_DDC=$WIN_DDC, MAC_DDC=$MAC_DDC)" >&2; exit 1
fi
if ! validate_port "$LOG_PORT"; then
  LOG_PORT="$LOG_PORT_DEFAULT"
fi

LOG_TOKEN="$PREV_LOG_TOKEN"
if [ -z "$LOG_TOKEN" ] || [ "$LOG_TOKEN" = "macwinkvm-log" ]; then
  LOG_TOKEN="$("$PYTHON_BIN" -c 'import secrets; print(secrets.token_hex(24))')"
fi

# 1. 下载、SHA-256 校验并安装 App
install_dmg_app() {
  local app_name="$1"
  local url="$2"
  local expected_sha="$3"
  local target="/Applications/${app_name}"

  if [ -d "$target" ]; then
    if codesign --verify --deep --strict "$target" >/dev/null 2>&1; then
      ok "已安装 ${app_name}（签名校验通过），跳过下载。"
    else
      ok "已安装 ${app_name}，跳过下载。"
    fi
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    info "[DRY-RUN] 将下载 ${url} 并校验 SHA-256=${expected_sha} 后安装到 ${target}"
    return 0
  fi

  local tmpdir dmg mnt src_app actual_sha
  tmpdir="$(mktemp -d)"
  dmg="${tmpdir}/app.dmg"
  mnt="${tmpdir}/mnt"
  mkdir -p "$mnt"

  info "正在下载 ${app_name}..."
  curl -fL --retry 2 --progress-bar "$url" -o "$dmg"

  actual_sha="$(shasum -a 256 "$dmg" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  if [ "$actual_sha" != "$expected_sha" ]; then
    rm -rf "$tmpdir"
    echo "[FAIL] ${app_name} SHA-256 校验失败！期望: ${expected_sha}，实际: ${actual_sha}" >&2
    exit 1
  fi
  ok "${app_name} SHA-256 完整性校验通过。"

  info "正在挂载并校验安装 ${app_name}..."
  (yes || true) | PAGER=cat hdiutil attach "$dmg" -nobrowse -quiet -mountpoint "$mnt" >/dev/null
  src_app="$(find "$mnt" -maxdepth 2 -name "*.app" | head -n 1)"
  if [ -z "$src_app" ]; then
    hdiutil detach "$mnt" -quiet || true
    rm -rf "$tmpdir"
    echo "[FAIL] DMG 中未找到 .app 文件" >&2
    exit 1
  fi

  if ! codesign --verify --deep --strict "$src_app" >/dev/null 2>&1; then
    warn "${app_name} codesign 深度校验返回告警（将继续安装已通过 SHA-256 校验的官方包）"
  fi

  rm -rf "$target"
  cp -R "$src_app" "$target"
  hdiutil detach "$mnt" -quiet || true
  rm -rf "$tmpdir"
  ok "${app_name} 安装完成。"
}

install_m1ddc() {
  if [ -x "$M1DDC_BIN" ] && "$M1DDC_BIN" display list >/dev/null 2>&1; then
    ok "已安装轻量切屏工具 m1ddc (${M1DDC_BIN})，跳过编译。"
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    info "[DRY-RUN] 将下载 m1ddc v${M1DDC_VER} 源码校验 SHA-256 并编译安装到 ${M1DDC_BIN}"
    return 0
  fi

  if ! command -v clang >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
    warn "未检测到 Xcode Command Line Tools (clang/make)，无法编译 m1ddc，自动回退 BetterDisplay。"
    DDC_TOOL="betterdisplay"
    return 0
  fi

  local tmpdir tgz actual_sha src_dir
  tmpdir="$(mktemp -d)"
  tgz="${tmpdir}/m1ddc.tar.gz"

  info "正在下载 m1ddc v${M1DDC_VER} 官方源码..."
  curl -fL --retry 2 --progress-bar "$M1DDC_URL" -o "$tgz"

  actual_sha="$(shasum -a 256 "$tgz" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  if [ "$actual_sha" != "$M1DDC_SHA256" ]; then
    rm -rf "$tmpdir"
    echo "[FAIL] m1ddc SHA-256 校验失败！期望: ${M1DDC_SHA256}，实际: ${actual_sha}" >&2
    exit 1
  fi
  ok "m1ddc SHA-256 完整性校验通过。"

  tar -xzf "$tgz" -C "$tmpdir"
  src_dir="$(find "$tmpdir" -maxdepth 1 -type d -name "m1ddc-*" | head -n 1)"
  if [ -z "$src_dir" ] || [ ! -f "${src_dir}/Makefile" ]; then
    rm -rf "$tmpdir"
    echo "[FAIL] m1ddc 源码解压异常" >&2
    exit 1
  fi

  info "正在本地编译 m1ddc（约 2 秒）..."
  if ! (cd "$src_dir" && make >/dev/null 2>&1); then
    rm -rf "$tmpdir"
    echo "[FAIL] m1ddc 编译失败（请检查 xcode-select --install）" >&2
    exit 1
  fi

  mkdir -p "$BIN_DIR"
  chmod 700 "$BIN_DIR" || true
  cp "${src_dir}/m1ddc" "$M1DDC_BIN"
  chmod 755 "$M1DDC_BIN"
  rm -rf "$tmpdir"
  ok "m1ddc v${M1DDC_VER} 编译并安装完成: ${M1DDC_BIN}"
}

if [ "$DDC_TOOL" = "m1ddc" ]; then
  install_m1ddc
fi
if [ "$DDC_TOOL" = "betterdisplay" ]; then
  install_dmg_app "BetterDisplay.app" "$BETTERDISPLAY_DMG_URL" "$BETTERDISPLAY_SHA256"
fi
install_dmg_app "Deskflow.app" "$DESKFLOW_DMG_URL" "$DESKFLOW_SHA256"

# 检测外接显示器持久化标识（若未连接则保留 manifest 中已保存的标识）
EXT_JSON="$(detect_external_display_json)"
DISP_UUID="$("$PYTHON_BIN" -c 'import json,sys; print(json.loads(sys.argv[1]).get("uuid",""))' "$EXT_JSON")"
DISP_SERIAL="$("$PYTHON_BIN" -c 'import json,sys; print(json.loads(sys.argv[1]).get("serial",""))' "$EXT_JSON")"
DISP_PRODUCT="$("$PYTHON_BIN" -c 'import json,sys; print(json.loads(sys.argv[1]).get("productName",""))' "$EXT_JSON")"

DISP_UUID="${DISP_UUID:-$PREV_DISP_UUID}"
DISP_SERIAL="${DISP_SERIAL:-$PREV_DISP_SERIAL}"
DISP_PRODUCT="${DISP_PRODUCT:-$PREV_DISP_PRODUCT}"

if [ -n "$DISP_UUID" ] || [ -n "$DISP_PRODUCT" ]; then
  ok "已绑定外接显示器标识: Product=${DISP_PRODUCT:-N/A} | Serial=${DISP_SERIAL:-N/A} | UUID=${DISP_UUID:-N/A}"
else
  info "当前未接外接显示器，切屏脚本将在运行时自动识别外接显示器（接好外接屏后可运行 --repair 锁定 UUID）。"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  info "[DRY-RUN] 计划配置：MAC_NAME=${MAC_NAME}, WIN_NAME=${WIN_NAME}, WIN_DDC=${WIN_DDC}, MAC_DDC=${MAC_DDC}, LOG_PORT=${LOG_PORT}, DDC_TOOL=${DDC_TOOL}, CORE_MODE=${CORE_MODE}"
  info "[DRY-RUN] 将备份并更新: ${SWITCH_SCRIPT}, ${SERVER_CONF}, ${DESKFLOW_CONF}"
  info "[DRY-RUN] 将安装 launchd 服务: ${PLIST_PATH}$( [ "$CORE_MODE" = "launchd" ] && echo " 与 ${DF_PLIST_PATH}" )"
  info "[DRY-RUN] 将写入清单: ${MANIFEST_PATH} 与 ${BOOTSTRAP_PATH}"
  exit 0
fi

# 2. 写配置前先优雅停止 launchd 托管核心及 GUI 进程，避免运行中覆盖或 KeepAlive 抢先拉起
mkdir -p "$DF_DIR" "$BIN_DIR" "$LOG_DIR" "$STATE_DIR" "$BACKUP_DIR"
chmod 700 "$BIN_DIR" "$LOG_DIR" "$STATE_DIR" "$BACKUP_DIR" || true

if launchctl print "gui/$(id -u)/${DF_LAUNCH_LABEL}" >/dev/null 2>&1; then
  info "正在暂停 launchd 托管的 deskflow-core 以安全更新配置..."
  launchctl bootout "gui/$(id -u)/${DF_LAUNCH_LABEL}" 2>/dev/null || true
  for _ in 1 2 3 4 5 6; do
    launchctl print "gui/$(id -u)/${DF_LAUNCH_LABEL}" >/dev/null 2>&1 || break
    sleep 0.5
  done
fi

if pgrep -f "Deskflow|deskflow-core" >/dev/null 2>&1; then
  info "正在优雅停止运行中的 Deskflow 进程以安全更新配置..."
  osascript -e 'tell application "Deskflow" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5; do
    pgrep -f "Deskflow|deskflow-core" >/dev/null 2>&1 || break
    sleep 1
  done
  pkill -x "deskflow-core" 2>/dev/null || true
  pkill -x "Deskflow" 2>/dev/null || true
  sleep 1
fi

backup_file_if_exists "$SWITCH_SCRIPT"
backup_file_if_exists "$SERVER_CONF"
backup_file_if_exists "$DESKFLOW_CONF"

# 3. 写入带前读校验、回读校验、重试、结构化日志和失败告警的 switch-to-win.sh（支持 m1ddc 零常驻 + BetterDisplay 回退）
cat > "$SWITCH_SCRIPT" <<EOF
#!/usr/bin/env bash
# 由 Deskflow 在离开 Mac 时自动触发：切换外接显示器到 Windows 信号源（v3.2：m1ddc 零常驻优先 / BetterDisplay 回退）
set -u

DDC_TOOL="${DDC_TOOL}"
M1DDC="${M1DDC_BIN}"
BD="/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
TARGET_DDC="${WIN_DDC}"
MAC_DDC="${MAC_DDC}"
DISPLAY_UUID="${DISP_UUID}"
DISPLAY_SERIAL="${DISP_SERIAL}"
DISPLAY_PRODUCT="${DISP_PRODUCT}"
LOG_DIR="\$HOME/Library/Deskflow/logs"
LOG_FILE="\${LOG_DIR}/switch-to-win.log"
STATE_DIR="\$HOME/Library/Deskflow/state"
FOCUS_FILE="\${STATE_DIR}/focus.json"

mkdir -p "\$LOG_DIR" "\$STATE_DIR"
# 原子记录当前 Deskflow 焦点已切往 Windows（防止自动重插/解锁监听误抢画面）
printf '{"focus":"win","ts":%s}\n' "\$(date +%s)" > "\${FOCUS_FILE}.tmp.\$\$" && mv -f "\${FOCUS_FILE}.tmp.\$\$" "\$FOCUS_FILE"
# 日志超过 200KB 自动截断保留最近 200 行
if [ -f "\$LOG_FILE" ] && [ "\$(wc -c < "\$LOG_FILE" 2>/dev/null || echo 0)" -gt 204800 ]; then
  tail -n 200 "\$LOG_FILE" > "\${LOG_FILE}.tmp" && mv "\${LOG_FILE}.tmp" "\$LOG_FILE"
fi

ts() { date '+%Y-%m-%dT%H:%M:%S%z'; }
notify_fail() {
  /usr/bin/osascript -e "display notification \"\$1\" with title \"MacWinKVM 切屏失败\"" >/dev/null 2>&1 || true
}
vcp_matches() {
  local raw="\$1" target="\$2"
  [[ "\$raw" =~ ^[0-9]+$ ]] || return 1
  [ "\$raw" -eq "\$target" ] && return 0
  [ \$(( raw & 255 )) -eq "\$target" ] && return 0
  return 1
}

START_MS="\$(date +%s)000"

# ========== 路径 A：m1ddc（零后台常驻，约 140ms 完成 DDC 切屏） ==========
if [ "\$DDC_TOOL" = "m1ddc" ] && [ -x "\$M1DDC" ]; then
  SEL_ARGS=()
  SEL_LABEL="default"
  if [ -n "\$DISPLAY_UUID" ]; then
    SEL_ARGS=(display "uuid=\${DISPLAY_UUID}")
    SEL_LABEL="uuid=\${DISPLAY_UUID}"
  elif [ -n "\$DISPLAY_SERIAL" ]; then
    SEL_ARGS=(display "serial=\${DISPLAY_SERIAL}")
    SEL_LABEL="serial=\${DISPLAY_SERIAL}"
  fi

  m1ddc_get_input() {
    if [ "\${#SEL_ARGS[@]}" -gt 0 ]; then
      "\$M1DDC" "\${SEL_ARGS[@]}" get input 2>/dev/null | tr -d '[:space:]' || true
    else
      "\$M1DDC" get input 2>/dev/null | tr -d '[:space:]' || true
    fi
  }

  m1ddc_set_input() {
    if [ "\${#SEL_ARGS[@]}" -gt 0 ]; then
      "\$M1DDC" "\${SEL_ARGS[@]}" set input "\$TARGET_DDC" 2>&1
    else
      "\$M1DDC" set input "\$TARGET_DDC" 2>&1
    fi
  }

  BEFORE="\$(m1ddc_get_input)"
  # 若更换视频接口导致 UUID 变化，自动按序列号 -> 默认外接屏回退
  if [ -z "\$BEFORE" ] && [ -n "\$DISPLAY_UUID" ] && [ -n "\$DISPLAY_SERIAL" ]; then
    SEL_ARGS=(display "serial=\${DISPLAY_SERIAL}")
    SEL_LABEL="serial=\${DISPLAY_SERIAL}"
    BEFORE="\$(m1ddc_get_input)"
  fi
  if [ -z "\$BEFORE" ] && [ "\${#SEL_ARGS[@]}" -gt 0 ]; then
    SEL_ARGS=()
    SEL_LABEL="default"
    BEFORE="\$(m1ddc_get_input)"
  fi

  if vcp_matches "\$BEFORE" "\$TARGET_DDC"; then
    echo "\$(ts) status=ALREADY_SET tool=m1ddc selector=\${SEL_LABEL} target=\${TARGET_DDC} before=\${BEFORE}" >> "\$LOG_FILE"
    exit 0
  fi

  SET_RC=0
  SET_OUT="\$(m1ddc_set_input)" || SET_RC=\$?
  sleep 0.35
  AFTER="\$(m1ddc_get_input)"

  # 若命令失败或回读仍停留在 Mac 原输入口，再重试一次
  if [ "\$SET_RC" -ne 0 ] || vcp_matches "\$AFTER" "\$MAC_DDC"; then
    SET_RC=0
    SET_OUT="\$(m1ddc_set_input)" || SET_RC=\$?
    sleep 0.35
    AFTER="\$(m1ddc_get_input)"
  fi

  END_MS="\$(date +%s)000"
  ELAPSED=\$(( END_MS - START_MS ))
  CLEAN_OUT="\$(printf '%s' "\$SET_OUT" | tr '\n' ' ' | cut -c1-160)"

  if [ "\$SET_RC" -ne 0 ]; then
    echo "\$(ts) status=FAILED tool=m1ddc rc=\${SET_RC} selector=\${SEL_LABEL} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER:-?} elapsedMs=\${ELAPSED} out=\"\${CLEAN_OUT}\"" >> "\$LOG_FILE"
    notify_fail "m1ddc 切屏命令失败 (rc=\${SET_RC})，请检查显示器 DDC/CI"
    exit 1
  elif vcp_matches "\$AFTER" "\$TARGET_DDC"; then
    echo "\$(ts) status=OK_VERIFIED tool=m1ddc rc=0 selector=\${SEL_LABEL} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
    exit 0
  elif vcp_matches "\$AFTER" "\$MAC_DDC"; then
    echo "\$(ts) status=FAILED_STILL_ON_MAC tool=m1ddc rc=0 selector=\${SEL_LABEL} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
    notify_fail "显示器仍停留在 Mac 输入源(\${AFTER})，目标(\${TARGET_DDC})未生效"
    exit 1
  else
    echo "\$(ts) status=OK_SIGNAL_SWITCHED tool=m1ddc rc=0 selector=\${SEL_LABEL} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER:-disconnected} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
    exit 0
  fi
fi

# ========== 路径 B：BetterDisplay 回退（Intel Mac 或 --ddc-tool betterdisplay） ==========
if [ ! -x "\$BD" ]; then
  echo "\$(ts) status=FAILED reason=ddc_tool_missing target=\${TARGET_DDC}" >> "\$LOG_FILE"
  notify_fail "未找到 m1ddc 或 BetterDisplay，请重新运行 setup-mac.sh --repair"
  exit 1
fi

SELECTOR=""
if [ -n "\$DISPLAY_UUID" ]; then
  SELECTOR="-UUID=\${DISPLAY_UUID}"
elif [ -n "\$DISPLAY_SERIAL" ]; then
  SELECTOR="-alphanumericSerial=\${DISPLAY_SERIAL}"
elif [ -n "\$DISPLAY_PRODUCT" ]; then
  SELECTOR="-productName=\${DISPLAY_PRODUCT}"
else
  IDS_RAW="\$("\$BD" get -identifiers 2>/dev/null || true)"
  PY="\$(command -v python3 2>/dev/null || ([ -x /usr/bin/python3 ] && echo /usr/bin/python3) || true)"
  if [ -n "\$PY" ] && [ -n "\$IDS_RAW" ]; then
    AUTO_SEL="\$(printf '%s' "\$IDS_RAW" | "\$PY" -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    items = json.loads("[" + raw + "]") if not raw.startswith("[") else json.loads(raw)
except Exception:
    raise SystemExit(0)
for d in items:
    if d.get("deviceType") == "Display" and d.get("originalName") != "Color LCD":
        if d.get("UUID"): print("-UUID=" + str(d["UUID"])); raise SystemExit(0)
        if d.get("displayID"): print("-displayID=" + str(d["displayID"])); raise SystemExit(0)
' 2>/dev/null || true)"
    SELECTOR="\$AUTO_SEL"
  elif [ -n "\$IDS_RAW" ]; then
    AUTO_ID="\$(printf '%s\n' "\$IDS_RAW" | awk -F'"' '/"displayID"/ {id=\$4} /"originalName"/ && \$4 != "Color LCD" && id != "" {print id; exit}')"
    [ -n "\$AUTO_ID" ] && SELECTOR="-displayID=\${AUTO_ID}"
  fi
fi

if [ -z "\$SELECTOR" ]; then
  echo "\$(ts) status=FAILED tool=betterdisplay reason=no_external_display target=\${TARGET_DDC}" >> "\$LOG_FILE"
  notify_fail "未检测到外接显示器，切屏未执行"
  exit 1
fi

BEFORE="\$("\$BD" get "\$SELECTOR" -vcp=inputSelect -ddc 2>/dev/null | tr -d '[:space:]' || true)"
if vcp_matches "\$BEFORE" "\$TARGET_DDC"; then
  echo "\$(ts) status=ALREADY_SET tool=betterdisplay selector=\${SELECTOR} target=\${TARGET_DDC} before=\${BEFORE}" >> "\$LOG_FILE"
  exit 0
fi

SET_OUT=""
SET_RC=0
SET_OUT="\$("\$BD" set "\$SELECTOR" -vcp=inputSelect -ddc -value="\$TARGET_DDC" 2>&1)" || SET_RC=\$?
if [ "\$SET_RC" -ne 0 ]; then
  SET_RC=0
  SET_OUT="\$("\$BD" set "\$SELECTOR" -vcp=inputSelect -ddc="\$TARGET_DDC" 2>&1)" || SET_RC=\$?
fi

sleep 0.35
AFTER="\$("\$BD" get "\$SELECTOR" -vcp=inputSelect -ddc 2>/dev/null | tr -d '[:space:]' || true)"

if [ "\$SET_RC" -ne 0 ] || vcp_matches "\$AFTER" "\$MAC_DDC"; then
  SET_RC=0
  SET_OUT="\$("\$BD" set "\$SELECTOR" -vcp=inputSelect -ddc -value="\$TARGET_DDC" 2>&1)" || SET_RC=\$?
  sleep 0.35
  AFTER="\$("\$BD" get "\$SELECTOR" -vcp=inputSelect -ddc 2>/dev/null | tr -d '[:space:]' || true)"
fi

END_MS="\$(date +%s)000"
ELAPSED=\$(( END_MS - START_MS ))
CLEAN_OUT="\$(printf '%s' "\$SET_OUT" | tr '\n' ' ' | cut -c1-160)"

if [ "\$SET_RC" -ne 0 ]; then
  echo "\$(ts) status=FAILED tool=betterdisplay rc=\${SET_RC} selector=\${SELECTOR} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER:-?} elapsedMs=\${ELAPSED} out=\"\${CLEAN_OUT}\"" >> "\$LOG_FILE"
  notify_fail "BetterDisplay 切屏命令失败 (rc=\${SET_RC})，请检查 DDC/CI"
  exit 1
elif vcp_matches "\$AFTER" "\$TARGET_DDC"; then
  echo "\$(ts) status=OK_VERIFIED tool=betterdisplay rc=0 selector=\${SELECTOR} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
  exit 0
elif vcp_matches "\$AFTER" "\$MAC_DDC"; then
  echo "\$(ts) status=FAILED_STILL_ON_MAC tool=betterdisplay rc=0 selector=\${SELECTOR} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
  notify_fail "显示器仍停留在 Mac 输入源(\${AFTER})，目标(\${TARGET_DDC})未生效"
  exit 1
else
  echo "\$(ts) status=OK_SIGNAL_SWITCHED tool=betterdisplay rc=0 selector=\${SELECTOR} target=\${TARGET_DDC} before=\${BEFORE:-?} after=\${AFTER:-disconnected} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
  exit 0
fi
EOF
chmod 755 "$SWITCH_SCRIPT"

# 3b. 写入 Mac 端自动/手动拉回 Mac 画面脚本（用于 HDMI 拔线开会重插后自动抢回，以及 Win->Mac 兜底）
cat > "$SWITCH_TO_MAC_SCRIPT" <<EOF
#!/usr/bin/env bash
# 将外接显示器从 Windows 拉回 Mac 输入源（v3.3：支持 HDMI 重插自动拉回、解锁恢复、enter_fallback 兜底与手动调用）
set -u

REASON="manual"
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --reason)
      shift
      [ "\$#" -gt 0 ] && REASON="\$1"
      ;;
    --reason=*)
      REASON="\${1#*=}"
      ;;
  esac
  shift || true
done

DDC_TOOL="${DDC_TOOL}"
M1DDC="${M1DDC_BIN}"
BD="/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
MAC_DDC="${MAC_DDC}"
WIN_DDC="${WIN_DDC}"
DISPLAY_UUID="${DISP_UUID}"
DISPLAY_SERIAL="${DISP_SERIAL}"
DISPLAY_PRODUCT="${DISP_PRODUCT}"
LOG_DIR="\$HOME/Library/Deskflow/logs"
LOG_FILE="\${LOG_DIR}/switch-to-mac.log"
STATE_DIR="\$HOME/Library/Deskflow/state"
FOCUS_FILE="\${STATE_DIR}/focus.json"

mkdir -p "\$LOG_DIR" "\$STATE_DIR"
if [ -f "\$LOG_FILE" ] && [ "\$(wc -c < "\$LOG_FILE" 2>/dev/null || echo 0)" -gt 204800 ]; then
  tail -n 200 "\$LOG_FILE" > "\${LOG_FILE}.tmp" && mv "\${LOG_FILE}.tmp" "\$LOG_FILE"
fi

ts() { date '+%Y-%m-%dT%H:%M:%S%z'; }
notify_fail() {
  /usr/bin/osascript -e "display notification \"\$1\" with title \"MacWinKVM 自动切回 Mac\"" >/dev/null 2>&1 || true
}
vcp_matches() {
  local raw="\$1" target="\$2"
  [[ "\$raw" =~ ^[0-9]+$ ]] || return 1
  [ "\$raw" -eq "\$target" ] && return 0
  [ \$(( raw & 255 )) -eq "\$target" ] && return 0
  return 1
}
mark_focus_mac() {
  printf '{"focus":"mac","ts":%s}\n' "\$(date +%s)" > "\${FOCUS_FILE}.tmp.\$\$" && mv -f "\${FOCUS_FILE}.tmp.\$\$" "\$FOCUS_FILE"
}

START_MS="\$(date +%s)000"

# ========== 路径 A：m1ddc（支持通过非活动 HDMI DDC 直接把显示器拉回 Mac） ==========
if [ "\$DDC_TOOL" = "m1ddc" ] && [ -x "\$M1DDC" ]; then
  SEL_ARGS=()
  SEL_LABEL="default"
  if [ -n "\$DISPLAY_UUID" ]; then
    SEL_ARGS=(display "uuid=\${DISPLAY_UUID}")
    SEL_LABEL="uuid=\${DISPLAY_UUID}"
  elif [ -n "\$DISPLAY_SERIAL" ]; then
    SEL_ARGS=(display "serial=\${DISPLAY_SERIAL}")
    SEL_LABEL="serial=\${DISPLAY_SERIAL}"
  fi

  m1ddc_get_input() {
    local out
    if [ "\${#SEL_ARGS[@]}" -gt 0 ]; then
      out="\$("\$M1DDC" "\${SEL_ARGS[@]}" get input 2>/dev/null | tr -d '[:space:]' || true)"
    else
      out="\$("\$M1DDC" get input 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    [[ "\$out" =~ ^[0-9]+$ ]] && printf '%s' "\$out" || true
  }

  m1ddc_set_mac() {
    if [ "\${#SEL_ARGS[@]}" -gt 0 ]; then
      "\$M1DDC" "\${SEL_ARGS[@]}" set input "\$MAC_DDC" 2>&1
    else
      "\$M1DDC" set input "\$MAC_DDC" 2>&1
    fi
  }

  BEFORE="\$(m1ddc_get_input)"
  if [ -z "\$BEFORE" ] && [ -n "\$DISPLAY_UUID" ] && [ -n "\$DISPLAY_SERIAL" ]; then
    SEL_ARGS=(display "serial=\${DISPLAY_SERIAL}")
    SEL_LABEL="serial=\${DISPLAY_SERIAL}"
    BEFORE="\$(m1ddc_get_input)"
  fi
  if [ -z "\$BEFORE" ] && [ "\${#SEL_ARGS[@]}" -gt 0 ]; then
    SEL_ARGS=()
    SEL_LABEL="default"
    BEFORE="\$(m1ddc_get_input)"
  fi
  # 热插拔刚完成时 HDMI DDC 可能还在握手中，非 enter_fallback 模式下补读一次
  if [ -z "\$BEFORE" ] && [ "\$REASON" != "enter_fallback" ]; then
    sleep 1.0
    BEFORE="\$(m1ddc_get_input)"
  fi

  if vcp_matches "\$BEFORE" "\$MAC_DDC"; then
    echo "\$(ts) status=ALREADY_ON_MAC reason=\${REASON} tool=m1ddc selector=\${SEL_LABEL} target=\${MAC_DDC} before=\${BEFORE}" >> "\$LOG_FILE"
    exit 0
  fi

  # enter_fallback 仅在明确确认显示器仍卡在 Win 输入源时才介入，避免干扰正常切换过程
  if [ "\$REASON" = "enter_fallback" ]; then
    if ! vcp_matches "\$BEFORE" "\$WIN_DDC"; then
      exit 0
    fi
  elif [ -z "\$BEFORE" ] && [ "\$REASON" != "manual" ]; then
    echo "\$(ts) status=SKIP_NO_DDC reason=\${REASON} tool=m1ddc selector=\${SEL_LABEL} target=\${MAC_DDC}" >> "\$LOG_FILE"
    exit 0
  fi

  SET_RC=0
  SET_OUT="\$(m1ddc_set_mac)" || SET_RC=\$?
  # 实测 DELL 显示器从 DP1 切回 HDMI1 时约需 2.0s 完成信号锁相，切早回读会出现 no valid reply
  sleep 2.2
  AFTER="\$(m1ddc_get_input)"
  if [ -z "\$AFTER" ]; then
    sleep 1.0
    AFTER="\$(m1ddc_get_input)"
  fi

  if [ "\$SET_RC" -ne 0 ] || vcp_matches "\$AFTER" "\$WIN_DDC"; then
    SET_RC=0
    SET_OUT="\$(m1ddc_set_mac)" || SET_RC=\$?
    sleep 2.2
    AFTER="\$(m1ddc_get_input)"
  fi

  END_MS="\$(date +%s)000"
  ELAPSED=\$(( END_MS - START_MS ))
  CLEAN_OUT="\$(printf '%s' "\$SET_OUT" | tr '\n' ' ' | cut -c1-160)"

  if vcp_matches "\$AFTER" "\$MAC_DDC"; then
    mark_focus_mac
    echo "\$(ts) status=OK_RECLAIMED reason=\${REASON} tool=m1ddc rc=0 selector=\${SEL_LABEL} target=\${MAC_DDC} before=\${BEFORE:-?} after=\${AFTER} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
    exit 0
  elif [ "\$SET_RC" -ne 0 ]; then
    echo "\$(ts) status=FAILED reason=\${REASON} tool=m1ddc rc=\${SET_RC} selector=\${SEL_LABEL} target=\${MAC_DDC} before=\${BEFORE:-?} after=\${AFTER:-?} elapsedMs=\${ELAPSED} out=\"\${CLEAN_OUT}\"" >> "\$LOG_FILE"
    [ "\$REASON" = "manual" ] && notify_fail "m1ddc 切回 Mac 失败 (rc=\${SET_RC})"
    exit 1
  elif vcp_matches "\$AFTER" "\$WIN_DDC"; then
    echo "\$(ts) status=FAILED_STILL_ON_WIN reason=\${REASON} tool=m1ddc rc=0 selector=\${SEL_LABEL} target=\${MAC_DDC} before=\${BEFORE:-?} after=\${AFTER} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
    if [ "\$REASON" = "manual" ] || [ "\$REASON" = "replug" ]; then
      notify_fail "显示器停留在 Win 源(\${AFTER})，可按 Ctrl+Opt+2 再按 Ctrl+Opt+1 切回"
    fi
    exit 1
  else
    mark_focus_mac
    echo "\$(ts) status=OK_SENT reason=\${REASON} tool=m1ddc rc=0 selector=\${SEL_LABEL} target=\${MAC_DDC} before=\${BEFORE:-?} after=\${AFTER:-unknown} elapsedMs=\${ELAPSED}" >> "\$LOG_FILE"
    exit 0
  fi
fi

# ========== 路径 B：BetterDisplay 回退 ==========
if [ ! -x "\$BD" ]; then
  echo "\$(ts) status=SKIP_NO_TOOL reason=\${REASON} target=\${MAC_DDC}" >> "\$LOG_FILE"
  exit 0
fi
SELECTOR=""
[ -n "\$DISPLAY_UUID" ] && SELECTOR="-UUID=\${DISPLAY_UUID}"
[ -z "\$SELECTOR" ] && [ -n "\$DISPLAY_SERIAL" ] && SELECTOR="-alphanumericSerial=\${DISPLAY_SERIAL}"
[ -z "\$SELECTOR" ] && [ -n "\$DISPLAY_PRODUCT" ] && SELECTOR="-productName=\${DISPLAY_PRODUCT}"
[ -z "\$SELECTOR" ] && exit 0

BEFORE="\$("\$BD" get "\$SELECTOR" -vcp=inputSelect -ddc 2>/dev/null | tr -d '[:space:]' || true)"
if vcp_matches "\$BEFORE" "\$MAC_DDC"; then
  echo "\$(ts) status=ALREADY_ON_MAC reason=\${REASON} tool=betterdisplay selector=\${SELECTOR} target=\${MAC_DDC} before=\${BEFORE}" >> "\$LOG_FILE"
  exit 0
fi
if [ "\$REASON" = "enter_fallback" ] && ! vcp_matches "\$BEFORE" "\$WIN_DDC"; then
  exit 0
fi
"\$BD" set "\$SELECTOR" -vcp=inputSelect -ddc -value="\$MAC_DDC" >/dev/null 2>&1 || true
sleep 2.2
AFTER="\$("\$BD" get "\$SELECTOR" -vcp=inputSelect -ddc 2>/dev/null | tr -d '[:space:]' || true)"
if vcp_matches "\$AFTER" "\$MAC_DDC"; then
  mark_focus_mac
  echo "\$(ts) status=OK_RECLAIMED reason=\${REASON} tool=betterdisplay selector=\${SELECTOR} target=\${MAC_DDC} before=\${BEFORE:-?} after=\${AFTER}" >> "\$LOG_FILE"
  exit 0
fi
echo "\$(ts) status=SENT_UNVERIFIED reason=\${REASON} tool=betterdisplay selector=\${SELECTOR} target=\${MAC_DDC} before=\${BEFORE:-?} after=\${AFTER:-?}" >> "\$LOG_FILE"
EOF
chmod 755 "$SWITCH_TO_MAC_SCRIPT"

# 3c. 写入 Deskflow enterCommand 钩子（返回 Mac 时 5ms 内记录焦点，并在后台做一次 1.8s 兜底切源保护）
cat > "$ON_ENTER_MAC_SCRIPT" <<EOF
#!/usr/bin/env bash
# 由 Deskflow 在键鼠焦点返回 Mac 时触发（v3.3）
set -u
STATE_DIR="\$HOME/Library/Deskflow/state"
FOCUS_FILE="\${STATE_DIR}/focus.json"
mkdir -p "\$STATE_DIR"
printf '{"focus":"mac","ts":%s}\n' "\$(date +%s)" > "\${FOCUS_FILE}.tmp.\$\$" && mv -f "\${FOCUS_FILE}.tmp.\$\$" "\$FOCUS_FILE"
# 不阻塞 Deskflow 主流程：1.8s 后若 Windows 侧未成功把显示器切回 Mac，则由 Mac 侧 m1ddc 自动兜底切回
(sleep 1.8 && "\$HOME/Library/Deskflow/switch-to-mac.sh" --reason enter_fallback >/dev/null 2>&1) &
exit 0
EOF
chmod 755 "$ON_ENTER_MAC_SCRIPT"

# 初始化焦点状态为 mac（每次重启 deskflow-core 服务端默认焦点在 Mac）
printf '{"focus":"mac","ts":%s}\n' "$(date +%s)" > "${FOCUS_STATE_FILE}.tmp.$$" && mv -f "${FOCUS_STATE_FILE}.tmp.$$" "$FOCUS_STATE_FILE"
chmod 600 "$FOCUS_STATE_FILE" || true

# 4. 写入 deskflow-server.conf（保留 links 为空防单屏碰边误切，明确主热键）
cat > "$SERVER_CONF" <<EOF
# MacWinKVM v3 托管服务端配置
# 保持 links 为空：避免单屏模式下鼠标碰边缘误切到不可见的 Windows 屏幕
section: links
end

section: options
	# 主热键：Deskflow 在 macOS 上 super=Option(⌥)，因此 Control+Option+1/2 为主方案
	keystroke(control+super+1) = switchToScreen(${MAC_NAME})
	keystroke(control+super+2) = switchToScreen(${WIN_NAME})
	# 备用兼容热键：Control+Command+1/2（Deskflow macOS 映射 alt=Command(⌘)）
	keystroke(control+alt+1) = switchToScreen(${MAC_NAME})
	keystroke(control+alt+2) = switchToScreen(${WIN_NAME})
end
EOF

# 5. 非破坏性合并更新 Deskflow.conf（保留现有 [gui] / [internalConfig] / lastVersion；启用 enterCommand 焦点跟踪，关闭防息屏锁与冗余 Info 日志）
"$PYTHON_BIN" - "$DESKFLOW_CONF" "$MAC_NAME" "$WIN_NAME" "$SWITCH_SCRIPT" "$ON_ENTER_MAC_SCRIPT" "$SERVER_CONF" "$DF_DIR" "$CORE_MODE" <<'PY'
import pathlib, sys
from collections import OrderedDict

conf_path = pathlib.Path(sys.argv[1])
mac_name, win_name, switch_script, on_enter_mac_script, server_conf, df_dir, core_mode = sys.argv[2:9]

sections: "OrderedDict[str, OrderedDict[str, str]]" = OrderedDict()
current = None
if conf_path.exists():
    for raw in conf_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            sections.setdefault(current, OrderedDict())
        elif "=" in raw and current is not None:
            k, v = raw.split("=", 1)
            sections[current][k.strip()] = v.strip()

def set_kv(sec: str, key: str, val: str, only_if_missing: bool = False):
    sections.setdefault(sec, OrderedDict())
    if only_if_missing and key in sections[sec]:
        return
    sections[sec][key] = val

set_kv(f"computer_{mac_name}", "name", mac_name)
set_kv(f"computer_{win_name}", "name", win_name)

set_kv("core", "computerName", mac_name)
set_kv("core", "coreMode", "2")
set_kv("core", "enableExitCommand", "true")
set_kv("core", "exitCommand", switch_script)
set_kv("core", "enableEnterCommand", "true")
set_kv("core", "enterCommand", on_enter_mac_script)
set_kv("core", "port", "24800")
# 关闭防息屏电源锁（消除 PreventUserIdleDisplaySleep，避免长期阻断显示休眠与能耗）
set_kv("core", "preventSleep", "false")

set_kv("gui", "autoHide", "true", only_if_missing=True)
set_kv("gui", "closeToTray", "true", only_if_missing=True)
set_kv("gui", "logExpanded", "false")
# launchd 托管模式下手动打开 GUI 时不抢占 24800 端口；GUI 模式下自动拉起核心
set_kv("gui", "startCoreWithGui", "false" if core_mode == "launchd" else "true")

set_kv("log", "file", f"{df_dir}/deskflow.log")
set_kv("log", "level", "Warning")
set_kv("log", "toFile", "true")

set_kv("server", "externalConfig", "true")
set_kv("server", "externalConfigFile", server_conf)

out_lines = []
for sec, kv in sections.items():
    out_lines.append(f"[{sec}]")
    for k, v in kv.items():
        out_lines.append(f"{k}={v}")
    out_lines.append("")

tmp = conf_path.with_suffix(".conf.tmp")
tmp.write_text("\n".join(out_lines), encoding="utf-8")
tmp.replace(conf_path)
PY
ok "已安全合并写入 Deskflow.conf（已关闭 preventSleep 防息屏锁并将日志降噪为 Warning）。"

# 6. 先写入初始 manifest（含随机 Token、运行模式与源目录供局域网热更新使用），供 launchd 服务加载
"$PYTHON_BIN" - "$MANIFEST_PATH" "$MAC_NAME" "$MAC_MDNS" "$MAC_IP" "$WIN_NAME" "$WIN_DDC" "$MAC_DDC" "$LOG_PORT" "$LOG_TOKEN" "$DESKFLOW_VER" "$BETTERDISPLAY_VER" "$DISP_UUID" "$DISP_SERIAL" "$DISP_PRODUCT" "$SCRIPT_DIR" "$DDC_TOOL" "$CORE_MODE" "$M1DDC_VER" <<'PY'
import datetime, json, os, pathlib, sys
p = pathlib.Path(sys.argv[1])
data = {
    "schema_version": 3,
    "updated_at": datetime.datetime.now().isoformat(timespec="seconds"),
    "mac_name": sys.argv[2],
    "mac_hostname": sys.argv[3],
    "mac_ip": sys.argv[4],
    "win_name": sys.argv[5],
    "win_ddc": int(sys.argv[6]),
    "mac_ddc": int(sys.argv[7]),
    "log_port": int(sys.argv[8]),
    "log_token": sys.argv[9],
    "deskflow_version": sys.argv[10],
    "betterdisplay_version": sys.argv[11],
    "display_uuid": sys.argv[12],
    "display_serial": sys.argv[13],
    "display_product": sys.argv[14],
    "source_dir": sys.argv[15],
    "ddc_tool": sys.argv[16],
    "core_mode": sys.argv[17],
    "m1ddc_version": sys.argv[18],
}
tmp = p.with_suffix(".json.tmp")
tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
os.chmod(tmp, 0o600)
tmp.replace(p)
PY

# 7. 安装并启动低开销 launchd 日志/热更新服务（ProcessType=Background + Nice=10，零 fork 私有网段监听）
if [ -f "${SCRIPT_DIR}/mac-log-server.py" ]; then
  cp "${SCRIPT_DIR}/mac-log-server.py" "$INSTALLED_LOG_SERVER"
  chmod 700 "$INSTALLED_LOG_SERVER"
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LAUNCH_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${PYTHON_BIN}</string>
    <string>${INSTALLED_LOG_SERVER}</string>
    <string>--port</string>
    <string>${LOG_PORT}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>Nice</key>
  <integer>10</integer>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/log-server.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/log-server.err.log</string>
</dict>
</plist>
EOF
  reload_launch_agent "$LAUNCH_LABEL" "$PLIST_PATH"

  LOG_OK=0
  for _ in 1 2 3 4 5 6; do
    if curl -fsS --max-time 2 "http://127.0.0.1:${LOG_PORT}/health" >/dev/null 2>&1; then
      LOG_OK=1
      break
    fi
    sleep 0.5
  done
  if [ "$LOG_OK" -eq 1 ]; then
    ok "launchd 日志/热更新服务已启动并自检通过 (http://127.0.0.1:${LOG_PORT}/health)"
  else
    fail "launchd 日志/热更新服务启动失败，请查看 ${LOG_DIR}/log-server.err.log"
  fi
else
  warn "未在 ${SCRIPT_DIR} 找到 mac-log-server.py，跳过日志服务安装。"
fi

# 8. 按所选模式配置自启并启动服务（极简零常驻：退出并移出 BetterDisplay/Deskflow GUI，由 launchd 托管 deskflow-core）
if [ "$DDC_TOOL" = "m1ddc" ]; then
  remove_login_item "BetterDisplay"
  if pgrep -x "BetterDisplay" >/dev/null 2>&1; then
    info "正在退出不再需要常驻的 BetterDisplay（保留 /Applications/BetterDisplay.app，可按需自行卸载）..."
    osascript -e 'tell application "BetterDisplay" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4; do
      pgrep -x "BetterDisplay" >/dev/null 2>&1 || break
      sleep 0.5
    done
    pkill -x "BetterDisplay" 2>/dev/null || true
    ok "BetterDisplay 已退出（释放约 80MB 内存与后台唤醒）。"
  fi
else
  ensure_login_item "BetterDisplay"
  info "正在启动 BetterDisplay..."
  open -a "BetterDisplay" || warn "无法自动启动 BetterDisplay"
  sleep 1
fi

if [ "$CORE_MODE" = "launchd" ]; then
  remove_login_item "Deskflow"

  # 首次在全新 Mac 安装时，若尚无 TLS 证书，短暂拉起一次 Deskflow.app 自动签发 deskflow.pem 后退出
  if [ ! -f "${DF_DIR}/tls/deskflow.pem" ]; then
    info "首次安装未检测到 TLS 证书，短暂启动 Deskflow 生成 deskflow.pem..."
    open -a "Deskflow" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do
      [ -f "${DF_DIR}/tls/deskflow.pem" ] && break
      sleep 1
    done
    osascript -e 'tell application "Deskflow" to quit' >/dev/null 2>&1 || true
    sleep 1
    pkill -x "deskflow-core" 2>/dev/null || true
    pkill -x "Deskflow" 2>/dev/null || true
  fi

  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$DF_PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${DF_LAUNCH_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/Deskflow.app/Contents/MacOS/deskflow-core</string>
    <string>server</string>
    <string>--settings</string>
    <string>${DESKFLOW_CONF}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>3</integer>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/deskflow-core.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/deskflow-core.err.log</string>
</dict>
</plist>
EOF
  info "正在以 launchd 无头模式启动 deskflow-core (${DF_LAUNCH_LABEL})..."
  reload_launch_agent "$DF_LAUNCH_LABEL" "$DF_PLIST_PATH"
else
  unload_launch_agent "$DF_LAUNCH_LABEL" "$DF_PLIST_PATH"
  ensure_login_item "Deskflow"
  info "正在以 GUI 模式启动 Deskflow..."
  open -a "Deskflow" || warn "无法自动启动 Deskflow"
fi

DF_READY=0
for _ in 1 2 3 4 5 6 7 8; do
  if lsof -nP -iTCP:24800 -sTCP:LISTEN >/dev/null 2>&1; then
    DF_READY=1
    break
  fi
  sleep 1
done

if [ "$DF_READY" -eq 1 ]; then
  ok "Deskflow 服务端已就绪，24800 端口监听正常。"
else
  warn "Deskflow 已启动，但 8 秒内未检测到 24800 监听（如为首次运行，请在系统设置授予 Deskflow【辅助功能】与【输入监控】权限，或临时运行 --gui-mode 触发系统授权弹窗）。"
fi

# 9. 读取 Mac TLS 指纹，回写 manifest 并生成 win-bootstrap.json（供拷贝到 Windows 自动配对）
MAC_TLS_FP="$(get_mac_tls_fingerprint)"
if [ -n "$MAC_TLS_FP" ]; then
  ok "已读取 Mac TLS 指纹: ${MAC_TLS_FP}"
else
  warn "未检测到 ${DF_DIR}/tls/deskflow.pem，Windows 首次连入时需在 GUI 手动确认 TLS 指纹。"
fi

"$PYTHON_BIN" - "$MANIFEST_PATH" "$BOOTSTRAP_PATH" "$MAC_TLS_FP" <<'PY'
import json, os, pathlib, sys
mp, bp, fp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
data = json.loads(mp.read_text(encoding="utf-8"))
data["mac_tls_fingerprint"] = fp
tmp_m = mp.with_suffix(".json.tmp")
tmp_m.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
os.chmod(tmp_m, 0o600)
tmp_m.replace(mp)

bootstrap = {
    "schema_version": 3,
    "mac_ip": data.get("mac_ip", ""),
    "mac_hostname": data.get("mac_hostname", ""),
    "win_name": data.get("win_name", "win-pc"),
    "mac_ddc": data.get("mac_ddc", 17),
    "log_port": data.get("log_port", 24899),
    "log_token": data.get("log_token", ""),
    "mac_tls_fingerprint": fp,
}
tmp_b = bp.with_suffix(".json.tmp")
tmp_b.write_text(json.dumps(bootstrap, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
os.chmod(tmp_b, 0o600)
tmp_b.replace(bp)
PY
ok "已生成 Windows 自动配对引导文件: ${BOOTSTRAP_PATH}"

printf "\n${C_BOLD}=========================================================${C_RESET}\n"
if [ "${#FAILURES[@]}" -eq 0 ]; then
  printf "${C_GREEN}✅ Mac 端部署完成（失败: 0，警告: %d）${C_RESET}\n" "${#WARNINGS[@]}"
else
  printf "${C_RED}⚠️ Mac 端部署结束，但有 %d 项阻断失败、%d 项警告${C_RESET}\n" "${#FAILURES[@]}" "${#WARNINGS[@]}"
fi
printf "${C_BOLD}=========================================================${C_RESET}\n"
printf "关键路径与状态：\n"
printf "  • 运行架构 : DDC=%s | Deskflow核心=%s\n" "$DDC_TOOL" "$CORE_MODE"
printf "  • 主配置   : %s\n" "$DESKFLOW_CONF"
printf "  • 热键配置 : %s\n" "$SERVER_CONF"
printf "  • 切屏脚本 : %s (目标输入: %s，日志: %s/switch-to-win.log)\n" "$SWITCH_SCRIPT" "$WIN_DDC" "$LOG_DIR"
printf "  • 日志页面 : http://127.0.0.1:%s/?token=%s\n" "$LOG_PORT" "$LOG_TOKEN"
printf "  • 引导文件 : %s\n\n" "$BOOTSTRAP_PATH"
printf "${C_BOLD}接下来去 Windows 电脑（免拷贝热更新方式）：${C_RESET}\n"
printf "  1. 在 Mac 运行 ${C_CYAN}bash \"%s/setup-mac.sh\" --win-cmd${C_RESET}，复制输出的一行 PowerShell 命令到 Windows 运行即可；\n" "$SCRIPT_DIR"
printf "  2. 以后只要 Mac 端改了脚本，在 Windows 桌面直接双击 ${C_GREEN}一键热更新-KVM.bat${C_RESET} 自动拉取并校验更新，无需再拷贝文件夹。\n\n"
printf "${C_BOLD}日常切换热键（Mac 键盘）：${C_RESET}\n"
printf "  • 切到 Windows : ${C_YELLOW}Control + Option + 2${C_RESET}\n"
printf "  • 切回 Mac     : ${C_YELLOW}Control + Option + 1${C_RESET}\n"
printf "  • 健康自检     : ${C_CYAN}bash %s/setup-mac.sh --check${C_RESET}\n\n" "$SCRIPT_DIR"

[ "${#FAILURES[@]}" -eq 0 ]
