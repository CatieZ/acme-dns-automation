#!/usr/bin/env bash
# 一键安装脚本：从 GitHub 下载本仓库源码，交互式生成配置，然后调用 install.sh。
#
# 推荐用法（需要 root）：
#   curl -fsSL https://raw.githubusercontent.com/CatieZ/acme-dns-automation/main/oneclick.sh | sudo bash
#
# 非交互用法（适合自动化）：先通过环境变量提供必需值（DOMAINS、ACME_EMAIL、
# CF_Token，以及 CF_Account_ID 或 CF_Zone_ID），再运行。可选变量见
# config.env.example，例如 CERT_DIR、RELOAD_CMD、STAGING、SCHEDULER。
# 注意：不要在有他人可见命令行的环境里把密钥直接写在命令行参数上。
set -euo pipefail
umask 077

REPO_OWNER="CatieZ"
REPO_NAME="acme-dns-automation"
REPO_REF="${ACME_DNS_REF:-main}"
ARCHIVE_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}/archive/${REPO_REF}.tar.gz"
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}/oneclick.sh"

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '[%s] 警告: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die() {
  printf '[%s] 错误: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
  exit 1
}

is_yes() {
  case "${1,,}" in
    yes | y | true | 1 | on) return 0 ;;
    *) return 1 ;;
  esac
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  die "请使用 root 运行，例如：curl -fsSL $RAW_URL | sudo bash"
fi

for cmd in curl tar mktemp; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令：$cmd"
done

prompt_available() {
  if [[ -t 0 ]]; then
    return 0
  fi
  # 通过 curl | bash 运行时 stdin 是管道，但交互终端通常仍可通过 /dev/tty 读取。
  if { true </dev/tty; } 2>/dev/null; then
    return 0
  fi
  return 1
}

ask_required() {
  local __var="$1" __prompt="$2" __value=""
  if [[ -n "${!__var:-}" ]]; then
    return 0
  fi
  prompt_available || die "非交互模式：请通过环境变量设置 $__var"
  read -r -p "$__prompt: " __value </dev/tty || die "读取输入失败"
  [[ -n "$__value" ]] || die "$__var 不能为空"
  printf -v "$__var" '%s' "$__value"
}

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

log "下载源码：$ARCHIVE_URL"
if ! curl -fsSL --max-time 120 "$ARCHIVE_URL" -o "$WORK_DIR/src.tar.gz"; then
  die "源码下载失败，请检查网络或稍后重试"
fi
mkdir -p "$WORK_DIR/src"
if ! tar -xzf "$WORK_DIR/src.tar.gz" -C "$WORK_DIR/src" --strip-components=1; then
  die "源码解压失败"
fi
[[ -f "$WORK_DIR/src/install.sh" ]] || die "下载的源码不完整（缺少 install.sh）"

# ---------- 收集配置 ----------
ask_required DOMAINS "要申请的域名（空格分隔，第一个必须是非泛域名，例如 example.com www.example.com *.example.com）"
ask_required ACME_EMAIL "ACME 账户邮箱"

if [[ -z "${CF_Token:-}" && ! (-n "${CF_Key:-}" && -n "${CF_Email:-}") ]]; then
  prompt_available || die "非交互模式：请设置 CF_Token（以及 CF_Account_ID 或 CF_Zone_ID），或设置 CF_Key + CF_Email"
  read -rsp "Cloudflare API Token（需含 区域:读取 + DNS:编辑，输入时不显示）: " CF_Token </dev/tty || die "读取输入失败"
  printf '\n'
fi

if [[ -n "${CF_Token:-}" ]]; then
  if [[ -z "${CF_Account_ID:-}" && -z "${CF_Zone_ID:-}" ]]; then
    prompt_available || die "非交互模式：使用 CF_Token 时请同时设置 CF_Account_ID 或 CF_Zone_ID"
    read -r -p "Cloudflare Account ID（推荐，多个 Zone 用这个；留空则改用 Zone ID）: " __cf_account </dev/tty || die "读取输入失败"
    if [[ -n "$__cf_account" ]]; then
      CF_Account_ID="$__cf_account"
    else
      read -r -p "Cloudflare Zone ID: " __cf_zone </dev/tty || die "读取输入失败"
      CF_Zone_ID="$__cf_zone"
    fi
  fi
  [[ -n "${CF_Account_ID:-}" || -n "${CF_Zone_ID:-}" ]] || die "使用 CF_Token 时必须提供 CF_Account_ID 或 CF_Zone_ID"
fi

DEFAULT_CERT_DIR="/etc/acme-dns/certs"
if [[ -z "${CERT_DIR:-}" ]]; then
  if prompt_available; then
    read -r -p "证书安装目录 [$DEFAULT_CERT_DIR]: " __cert_dir </dev/tty || die "读取输入失败"
    CERT_DIR="${__cert_dir:-$DEFAULT_CERT_DIR}"
  else
    CERT_DIR="$DEFAULT_CERT_DIR"
  fi
fi

DEFAULT_RELOAD_CMD=""
if [[ -z "${RELOAD_CMD+x}" ]]; then
  if prompt_available; then
    read -r -p "续期成功后的重载命令（回车表示不重载；示例：systemctl reload nginx / systemctl reload caddy / systemctl reload apache2）: " __reload_cmd </dev/tty || die "读取输入失败"
    RELOAD_CMD="${__reload_cmd:-$DEFAULT_RELOAD_CMD}"
  else
    RELOAD_CMD="$DEFAULT_RELOAD_CMD"
  fi
fi

if [[ -z "${STAGING:-}" ]]; then
  STAGING="no"
  if prompt_available; then
    read -r -p "是否先用 staging 测试？测试证书不受浏览器信任 [y/N]: " __staging </dev/tty || die "读取输入失败"
    if is_yes "${__staging:-no}"; then
      STAGING="yes"
    fi
  fi
fi

# 其余选项沿用 config.env.example 的默认值，可用环境变量覆盖。
CF_Token="${CF_Token:-}"
ACME_HOME="${ACME_HOME:-/root/.acme.sh}"
SERVER="${SERVER:-letsencrypt}"
KEYLENGTH="${KEYLENGTH:-ec-256}"
FORCE_ISSUE="${FORCE_ISSUE:-no}"
CF_Account_ID="${CF_Account_ID:-}"
CF_Zone_ID="${CF_Zone_ID:-}"
CF_Key="${CF_Key:-}"
CF_Email="${CF_Email:-}"
KEY_FILE="${KEY_FILE:-privkey.pem}"
FULLCHAIN_FILE="${FULLCHAIN_FILE:-fullchain.pem}"
CA_FILE="${CA_FILE-chain.pem}"
CERT_DIR_MODE="${CERT_DIR_MODE:-700}"
KEY_FILE_MODE="${KEY_FILE_MODE:-600}"
FULLCHAIN_FILE_MODE="${FULLCHAIN_FILE_MODE:-644}"
CA_FILE_MODE="${CA_FILE_MODE:-644}"
CERT_OWNER="${CERT_OWNER:-}"
CERT_GROUP="${CERT_GROUP:-}"
SCHEDULER="${SCHEDULER:-auto}"
RENEW_HOUR="${RENEW_HOUR:-3}"
RENEW_MINUTE="${RENEW_MINUTE:-17}"
RENEW_RANDOM_DELAY="${RENEW_RANDOM_DELAY:-1800}"
LOG_DIR="${LOG_DIR:-/var/log/acme-dns}"
WARN_DAYS="${WARN_DAYS:-21}"

CONFIG_FILE="$WORK_DIR/config.env"
put() { printf '%s=%q\n' "$1" "${!1}"; }
{
  printf '# 由 oneclick.sh 于 %s 生成\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  put DOMAINS
  put ACME_EMAIL
  put ACME_HOME
  put SERVER
  put KEYLENGTH
  put STAGING
  put FORCE_ISSUE
  put CF_Token
  put CF_Account_ID
  put CF_Zone_ID
  put CF_Key
  put CF_Email
  put CERT_DIR
  put KEY_FILE
  put FULLCHAIN_FILE
  put CA_FILE
  put CERT_DIR_MODE
  put KEY_FILE_MODE
  put FULLCHAIN_FILE_MODE
  put CA_FILE_MODE
  put CERT_OWNER
  put CERT_GROUP
  put RELOAD_CMD
  put SCHEDULER
  put RENEW_HOUR
  put RENEW_MINUTE
  put RENEW_RANDOM_DELAY
  put LOG_DIR
  put WARN_DAYS
} >"$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"

# 凭证已经写入临时配置，不再需要留在环境变量里。
unset CF_Token CF_Key CF_Email CF_Account_ID CF_Zone_ID || true

log "域名：$DOMAINS"
log "邮箱：$ACME_EMAIL"
log "证书目录：$CERT_DIR"
log "重载命令：${RELOAD_CMD:-（空，不重载）}"
log "调度：$SCHEDULER；staging：$STAGING"
log "开始执行安装 ..."

if ! bash "$WORK_DIR/src/install.sh" --config "$CONFIG_FILE"; then
  die "安装失败，请查看上面的错误信息；修复后可重新执行本脚本"
fi

log "一键安装完成。"
log "查看状态：/opt/acme-dns-automation/check.sh --config /etc/acme-dns/config.env"
log "手动续期：/opt/acme-dns-automation/renew.sh --config /etc/acme-dns/config.env"

if [[ -z "$RELOAD_CMD" ]]; then
  warn "未配置 RELOAD_CMD：证书续期后只会更新 $CERT_DIR 下的文件，不会自动通知服务重载。"
  warn "接入服务后，可编辑 /etc/acme-dns/config.env 设置 RELOAD_CMD，再运行 install.sh 使其生效。"
fi

if is_yes "$STAGING"; then
  warn "当前安装的是 staging 测试证书，不会被浏览器信任；验证通过后请编辑 /etc/acme-dns/config.env 把 STAGING 改为 no，并重新运行："
  warn "  /opt/acme-dns-automation/install.sh --config /etc/acme-dns/config.env --force"
fi
