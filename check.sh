#!/usr/bin/env bash
# 状态检查：显示证书主题、签发者、有效期、剩余天数、SAN、私钥匹配情况、
# acme.sh 列表以及自动续期调度状态。证书将过期（< WARN_DAYS）时返回 1。
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
  cat <<'EOF'
用法: ./check.sh [--config PATH]

--config 默认：/etc/acme-dns/config.env，其次 ./config.env
退出码：0 正常；1 证书缺失/已过期/即将过期/私钥不匹配。
EOF
}

CONFIG_SOURCE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      [[ $# -ge 2 ]] || die "--config 需要一个路径参数"
      CONFIG_SOURCE="$2"
      shift 2
      ;;
    --config=*)
      CONFIG_SOURCE="${1#*=}"
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "未知参数：$1（使用 --help 查看帮助）"
      ;;
  esac
done

if [[ -z "$CONFIG_SOURCE" ]]; then
  if [[ -f /etc/acme-dns/config.env ]]; then
    CONFIG_SOURCE="/etc/acme-dns/config.env"
  elif [[ -f "$SCRIPT_DIR/config.env" ]]; then
    CONFIG_SOURCE="$SCRIPT_DIR/config.env"
  else
    die "找不到配置文件，请用 --config 指定"
  fi
fi
[[ -f "$CONFIG_SOURCE" ]] || die "配置文件不存在：$CONFIG_SOURCE"

load_config "$CONFIG_SOURCE"
require_cmd openssl
require_cmd date

[[ "$CERT_DIR" == /* ]] || die "CERT_DIR 必须是绝对路径"
[[ "$WARN_DAYS" =~ ^[0-9]+$ ]] || die "WARN_DAYS 必须是非负整数"
WARN_DAYS=$((10#$WARN_DAYS))

CERT_PATH="$CERT_DIR/$FULLCHAIN_FILE"
KEY_PATH="$CERT_DIR/$KEY_FILE"
ACME_BIN="${ACME_HOME%/}/acme.sh"

log "配置文件：$CONFIG_SOURCE"
log "证书文件：$CERT_PATH"
log "私钥文件：$KEY_PATH"

if [[ ! -s "$CERT_PATH" ]]; then
  die "证书不存在或为空：$CERT_PATH（请先运行 install.sh）"
fi

echo "--- 证书信息 ---"
openssl x509 -in "$CERT_PATH" -noout -subject -issuer -dates | sed 's/^/  /'
openssl x509 -in "$CERT_PATH" -noout -ext subjectAltName 2>/dev/null | sed 's/^/  /' || true

not_after="$(openssl x509 -in "$CERT_PATH" -noout -enddate | cut -d= -f2-)"
end_epoch="$(date -d "$not_after" +%s)"
now_epoch="$(date +%s)"
seconds_left=$((end_epoch - now_epoch))
days_left=$((seconds_left / 86400))

echo "--- 剩余有效期 ---"
status=0
if ((seconds_left <= 0)); then
  printf '  已过期（%s）\n' "$not_after"
  status=1
elif ((seconds_left < WARN_DAYS * 86400)); then
  printf '  仅剩 %d 天（%s），低于告警阈值 %d 天\n' "$days_left" "$not_after" "$WARN_DAYS"
  status=1
else
  printf '  剩 %d 天（%s）\n' "$days_left" "$not_after"
fi

echo "--- 私钥匹配 ---"
if [[ ! -s "$KEY_PATH" ]]; then
  printf '  私钥不存在或为空：%s\n' "$KEY_PATH"
  status=1
else
  cert_hash="$(openssl x509 -in "$CERT_PATH" -noout -pubkey 2>/dev/null |
    openssl pkey -pubin -outform der 2>/dev/null |
    openssl dgst -sha256 2>/dev/null | awk '{print $NF}' || true)"
  key_hash="$(openssl pkey -in "$KEY_PATH" -pubout -outform der 2>/dev/null |
    openssl dgst -sha256 2>/dev/null | awk '{print $NF}' || true)"
  if [[ -n "$cert_hash" && "$cert_hash" == "$key_hash" ]]; then
    printf '  匹配\n'
  else
    printf '  不匹配（或无法读取私钥），请重新运行 install.sh\n'
    status=1
  fi
fi

echo "--- acme.sh 证书列表 ---"
if [[ -x "$ACME_BIN" ]]; then
  "$ACME_BIN" --list --home "$ACME_HOME" 2>/dev/null | sed 's/^/  /' || true
else
  printf '  未找到 %s\n' "$ACME_BIN"
fi

echo "--- 自动续期调度 ---"
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  if systemctl is-active --quiet acme-dns-renew.timer 2>/dev/null; then
    printf '  systemd timer：active\n'
  else
    printf '  systemd timer：未启用\n'
  fi
fi
if [[ -f /etc/cron.d/acme-dns-renew ]]; then
  printf '  cron 任务：/etc/cron.d/acme-dns-renew\n'
fi
if [[ -f "$LOG_DIR/renew.log" ]]; then
  printf '  cron 日志：%s\n' "$LOG_DIR/renew.log"
fi

if [[ $status -eq 0 ]]; then
  log "检查结果：OK"
else
  warn "检查结果：需要关注（见上）"
fi
exit "$status"
