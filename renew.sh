#!/usr/bin/env bash
# 续期入口：由 systemd timer / cron 调用，也可以手动执行。
# 它读取与 install.sh 相同的配置文件，带上 Cloudflare 凭证运行 acme.sh --cron。
# 续期成功后，acme.sh 会自动执行 install.sh 登记过的 RELOAD_CMD。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
  cat <<'EOF'
用法: sudo ./renew.sh [--config PATH]

检查并续期配置文件中启用的全部证书。
--config 默认：/etc/acme-dns/config.env，其次 ./config.env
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

require_root
require_cmd bash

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
validate_install_config
check_config_permissions "$CONFIG_SOURCE"

require_acme
export_cf_credentials

# 防止 systemd/cron/手动执行重叠。没有 flock 时退化为不锁并给出提示。
if command -v flock >/dev/null 2>&1; then
  exec 9>"$ACME_HOME/.acme-dns-renew.lock"
  if ! flock -n 9; then
    log "已有续期任务在运行，本次跳过"
    exit 0
  fi
else
  warn "系统缺少 flock，未启用并发锁"
fi

log "开始续期检查（acme.sh --cron）"
rc=0
"$ACME_BIN" --cron --home "$ACME_HOME" || rc=$?

case "$rc" in
  0)
    log "续期检查完成（已续期或无需处理）"
    ;;
  2)
    log "无需续期：证书仍在有效期内"
    ;;
  *)
    die "续期检查失败，acme.sh 退出码 $rc"
    ;;
esac
