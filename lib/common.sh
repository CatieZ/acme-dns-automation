#!/usr/bin/env bash
# acme-dns-automation 公共函数库，由 install.sh / renew.sh / check.sh 引用。
# 请不要直接执行本文件。

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

warn() {
  printf '[%s] 警告: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

die() {
  printf '[%s] 错误: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
  exit 1
}

# yes/y/true/1/on 均视为“是”
is_yes() {
  case "${1,,}" in
    yes | y | true | 1 | on) return 0 ;;
    *) return 1 ;;
  esac
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "请使用 root 运行（例如：sudo $0 ...）"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1，请先安装"
}

# 读取配置并补默认值。配置是 root 所有的可信 shell 文件。
load_config() {
  local config_file="$1"
  [[ -f "$config_file" ]] || die "配置文件不存在：$config_file"
  set -a
  # shellcheck disable=SC1090
  source "$config_file"
  set +a
  apply_defaults
}

apply_defaults() {
  ACME_HOME="${ACME_HOME:-/root/.acme.sh}"
  ACME_EMAIL="${ACME_EMAIL:-}"
  DOMAINS="${DOMAINS:-}"
  SERVER="${SERVER:-letsencrypt}"
  KEYLENGTH="${KEYLENGTH:-ec-384}"
  STAGING="${STAGING:-no}"
  FORCE_ISSUE="${FORCE_ISSUE:-no}"

  CF_Token="${CF_Token:-}"
  CF_Account_ID="${CF_Account_ID:-}"
  CF_Zone_ID="${CF_Zone_ID:-}"
  CF_Key="${CF_Key:-}"
  CF_Email="${CF_Email:-}"

  CERT_DIR="${CERT_DIR:-/etc/acme-dns/certs}"
  KEY_FILE="${KEY_FILE:-privkey.pem}"
  FULLCHAIN_FILE="${FULLCHAIN_FILE:-fullchain.pem}"
  CA_FILE="${CA_FILE-chain.pem}"
  CERT_DIR_MODE="${CERT_DIR_MODE:-700}"
  KEY_FILE_MODE="${KEY_FILE_MODE:-600}"
  FULLCHAIN_FILE_MODE="${FULLCHAIN_FILE_MODE:-644}"
  CA_FILE_MODE="${CA_FILE_MODE:-644}"
  CERT_OWNER="${CERT_OWNER:-}"
  CERT_GROUP="${CERT_GROUP:-}"
  RELOAD_CMD="${RELOAD_CMD:-}"

  SCHEDULER="${SCHEDULER:-auto}"
  RENEW_HOUR="${RENEW_HOUR:-3}"
  RENEW_MINUTE="${RENEW_MINUTE:-17}"
  RENEW_RANDOM_DELAY="${RENEW_RANDOM_DELAY:-1800}"
  LOG_DIR="${LOG_DIR:-/var/log/acme-dns}"

  WARN_DAYS="${WARN_DAYS:-21}"
}

check_config_permissions() {
  local file="$1" mode
  mode="$(stat -c '%a' "$file" 2>/dev/null || true)"
  if [[ -n "$mode" && "$mode" != "600" && "$mode" != "400" ]]; then
    warn "配置文件 $file 的权限是 $mode，里面可能包含 API 密钥，建议执行：chmod 600 $file"
  fi
}

# 把 DOMAINS（空格/逗号分隔）解析成 DOMAIN_LIST 数组，并校验格式。
parse_domains() {
  local raw="${DOMAINS//,/ }"
  # 换成单行后用 read -a 按空白切分：不会像未加引号的数组赋值那样展开通配符
  # （*.example.com 不能被当前目录里的同名文件“吃掉”）。
  raw="${raw//$'\n'/ }"
  read -r -a DOMAIN_LIST <<<"$raw" || true
  [[ "${#DOMAIN_LIST[@]}" -gt 0 ]] || die "DOMAINS 不能为空"

  local d key
  local -A seen=()
  local -a unique=()
  for d in "${DOMAIN_LIST[@]}"; do
    if ! [[ "$d" =~ ^(\*\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
      die "域名格式不合法：$d"
    fi
    key="${d,,}"
    if [[ -z "${seen[$key]:-}" ]]; then
      seen[$key]=1
      unique+=("$d")
    fi
  done
  DOMAIN_LIST=("${unique[@]}")

  MAIN_DOMAIN="${DOMAIN_LIST[0]}"
  if [[ "$MAIN_DOMAIN" == \*.* ]]; then
    die "DOMAINS 的第一个域名不能是泛域名（install-cert 用第一个域名定位证书），请把 example.com 放在第一位"
  fi
}

validate_cf_credentials() {
  if [[ -n "${CF_Token:-}" ]]; then
    if [[ -z "${CF_Account_ID:-}" && -z "${CF_Zone_ID:-}" ]]; then
      die "使用 CF_Token 时必须同时配置 CF_Account_ID 或 CF_Zone_ID（Cloudflare 域名 Overview 页面右侧 API 区域可复制）"
    fi
  elif [[ -n "${CF_Key:-}" && -n "${CF_Email:-}" ]]; then
    : # Global API Key 模式
  else
    die "未配置 Cloudflare 凭证：请填写 CF_Token + CF_Account_ID/CF_Zone_ID，或 CF_Key + CF_Email"
  fi
}

validate_install_config() {
  [[ "$ACME_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "ACME_EMAIL 格式不合法：$ACME_EMAIL"
  parse_domains
  validate_cf_credentials

  [[ "$ACME_HOME" == /* ]] || die "ACME_HOME 必须是绝对路径"
  [[ "$CERT_DIR" == /* ]] || die "CERT_DIR 必须是绝对路径"
  [[ "$LOG_DIR" == /* ]] || die "LOG_DIR 必须是绝对路径"

  if [[ "$KEYLENGTH" == "ec-256" ]]; then
    warn "KEYLENGTH=ec-256 已不被新版 acme.sh 接受，自动改用 ec-384"
    KEYLENGTH="ec-384"
  fi
  [[ "$KEYLENGTH" =~ ^(2048|3072|4096|ec-384|ec-521)$ ]] ||
    die "KEYLENGTH 值不合法：$KEYLENGTH（仅支持 2048 / 3072 / 4096 / ec-384 / ec-521）"
  [[ "$SERVER" =~ ^[A-Za-z0-9._:/-]+$ ]] || die "SERVER 格式不合法：$SERVER"

  case "${STAGING,,}" in
    yes | no | true | false | 1 | 0 | on | off) ;;
    *) die "STAGING 只能是 yes 或 no" ;;
  esac
  case "${FORCE_ISSUE,,}" in
    yes | no | true | false | 1 | 0 | on | off) ;;
    *) die "FORCE_ISSUE 只能是 yes 或 no" ;;
  esac

  local name value
  for name in KEY_FILE FULLCHAIN_FILE CA_FILE; do
    value="${!name}"
    [[ -z "$value" ]] && continue
    if [[ "$value" == */* || "$value" == "." || "$value" == ".." ]]; then
      die "$name 只能是纯文件名（不能包含 /）：$value"
    fi
  done
  [[ -n "$KEY_FILE" ]] || die "KEY_FILE 不能为空"
  [[ -n "$FULLCHAIN_FILE" ]] || die "FULLCHAIN_FILE 不能为空"

  [[ "$CERT_DIR_MODE" =~ ^[0-7]{3,4}$ ]] || die "CERT_DIR_MODE 必须是八进制权限，例如 700"
  [[ "$KEY_FILE_MODE" =~ ^[0-7]{3,4}$ ]] || die "KEY_FILE_MODE 必须是八进制权限，例如 600"
  [[ "$FULLCHAIN_FILE_MODE" =~ ^[0-7]{3,4}$ ]] || die "FULLCHAIN_FILE_MODE 必须是八进制权限，例如 644"
  [[ "$CA_FILE_MODE" =~ ^[0-7]{3,4}$ ]] || die "CA_FILE_MODE 必须是八进制权限，例如 644"

  case "$SCHEDULER" in
    auto | systemd | cron | none) ;;
    *) die "SCHEDULER 只能是 auto / systemd / cron / none" ;;
  esac

  [[ "$RENEW_HOUR" =~ ^[0-9]{1,2}$ ]] || die "RENEW_HOUR 必须是 0-23 的整数"
  [[ "$RENEW_MINUTE" =~ ^[0-9]{1,2}$ ]] || die "RENEW_MINUTE 必须是 0-59 的整数"
  [[ "$RENEW_RANDOM_DELAY" =~ ^[0-9]+$ ]] || die "RENEW_RANDOM_DELAY 必须是非负整数（秒）"
  [[ "$WARN_DAYS" =~ ^[0-9]+$ ]] || die "WARN_DAYS 必须是非负整数"
  RENEW_HOUR=$((10#$RENEW_HOUR))
  RENEW_MINUTE=$((10#$RENEW_MINUTE))
  RENEW_RANDOM_DELAY=$((10#$RENEW_RANDOM_DELAY))
  WARN_DAYS=$((10#$WARN_DAYS))
  ((RENEW_HOUR <= 23)) || die "RENEW_HOUR 必须在 0-23 之间"
  ((RENEW_MINUTE <= 59)) || die "RENEW_MINUTE 必须在 0-59 之间"
}

# 供 acme.sh 的 dns_cf 插件使用的环境变量。不要把密钥放到命令行参数里。
export_cf_credentials() {
  validate_cf_credentials
  if [[ -n "${CF_Token:-}" ]]; then
    export CF_Token
    if [[ -n "${CF_Account_ID:-}" ]]; then export CF_Account_ID; fi
    if [[ -n "${CF_Zone_ID:-}" ]]; then export CF_Zone_ID; fi
  else
    export CF_Key CF_Email
  fi
}

require_acme() {
  ACME_BIN="${ACME_HOME%/}/acme.sh"
  [[ -x "$ACME_BIN" ]] || die "未找到可执行的 acme.sh：$ACME_BIN（请先运行 install.sh）"
}

# 调用 Cloudflare API 的 GET 接口；成功（HTTP 200 且 success=true）返回 0。
# 凭证通过临时 curl 配置文件传入，避免出现在进程命令行里。
CF_HTTP_CODE=""
cf_api_ok() {
  local endpoint="$1" tmp body code
  tmp="$(mktemp)"
  body="$(mktemp)"
  chmod 600 "$tmp" "$body"

  if [[ -n "${CF_Token:-}" ]]; then
    printf 'header = "Authorization: Bearer %s"\n' "$CF_Token" >"$tmp"
  else
    printf 'header = "X-Auth-Email: %s"\nheader = "X-Auth-Key: %s"\n' "${CF_Email:-}" "${CF_Key:-}" >"$tmp"
  fi

  if code="$(curl -sS --max-time 25 -K "$tmp" -o "$body" -w '%{http_code}' \
    "https://api.cloudflare.com/client/v4/$endpoint")"; then
    CF_HTTP_CODE="$code"
    if [[ "$code" == "200" ]] && grep -q '"success"[[:space:]]*:[[:space:]]*true' "$body"; then
      rm -f "$tmp" "$body"
      return 0
    fi
  else
    CF_HTTP_CODE="000"
  fi

  rm -f "$tmp" "$body"
  return 1
}

# 安装前预检 Cloudflare 凭证，并确认 Token 能访问配置的 Zone / Account。
cloudflare_verify() {
  require_cmd curl
  validate_cf_credentials

  local endpoint
  if [[ -n "${CF_Token:-}" ]]; then
    if [[ -n "${CF_Zone_ID:-}" ]]; then
      endpoint="zones/${CF_Zone_ID}"
    else
      endpoint="zones?account.id=${CF_Account_ID}&per_page=1"
    fi
  else
    endpoint="user"
  fi

  if ! cf_api_ok "$endpoint"; then
    if [[ "$CF_HTTP_CODE" == "000" ]]; then
      die "无法连接 Cloudflare API（请检查网络、DNS 或代理设置）"
    fi
    die "Cloudflare 凭证/资源范围校验失败（HTTP ${CF_HTTP_CODE}）。请检查 CF_Token（或 CF_Key/CF_Email）、CF_Zone_ID / CF_Account_ID，以及 Token 权限是否包含 区域 → 读取（Zone → Zone → Read）和 DNS → 编辑（Zone → DNS → Edit）"
  fi
  log "Cloudflare 凭证与资源范围校验通过"
}
