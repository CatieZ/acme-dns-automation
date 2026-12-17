#!/usr/bin/env bash
# 一键安装：安装 acme.sh → 用 Cloudflare DNS-01 申请证书 →
# 安装证书到目标目录并配置续期重载 → 安装 systemd timer 或 cron 自动续期。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

CONFIG_SOURCE=""
FORCE_CLI="no"
STAGING_CLI=""
NO_SCHEDULE="no"

usage() {
  cat <<'EOF'
用法: sudo ./install.sh [选项]

选项:
  --config PATH    指定配置文件（默认：/etc/acme-dns/config.env，其次 ./config.env）
  --force          本次强制重新签发证书（会消耗 CA 签发频率额度）
  --staging        本次使用 CA staging 环境（仅用于测试，证书不被浏览器信任）
  --no-schedule    只签发/安装证书，不安装或修改自动续期调度
  -h, --help       显示本帮助

第一次运行前：
  cp config.env.example config.env && chmod 600 config.env
  编辑 config.env 填入域名、邮箱、Cloudflare 凭证和证书路径
EOF
}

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
    --force)
      FORCE_CLI="yes"
      shift
      ;;
    --staging)
      STAGING_CLI="yes"
      shift
      ;;
    --no-schedule)
      NO_SCHEDULE="yes"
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
require_cmd curl
require_cmd openssl
require_cmd mktemp
require_cmd bash
require_cmd readlink
BASH_BIN="$(command -v bash)"

if [[ -z "$CONFIG_SOURCE" ]]; then
  if [[ -f /etc/acme-dns/config.env ]]; then
    CONFIG_SOURCE="/etc/acme-dns/config.env"
  elif [[ -f "$SCRIPT_DIR/config.env" ]]; then
    CONFIG_SOURCE="$SCRIPT_DIR/config.env"
  else
    die "找不到配置文件。请先执行：cp $SCRIPT_DIR/config.env.example $SCRIPT_DIR/config.env && chmod 600 $SCRIPT_DIR/config.env，编辑后重新运行"
  fi
fi
[[ -f "$CONFIG_SOURCE" ]] || die "配置文件不存在：$CONFIG_SOURCE"

load_config "$CONFIG_SOURCE"
if [[ -n "$STAGING_CLI" ]]; then
  STAGING="$STAGING_CLI"
fi
if [[ "$FORCE_CLI" == "yes" ]]; then
  FORCE_ISSUE="yes"
fi
if [[ "$NO_SCHEDULE" == "yes" ]]; then
  SCHEDULER="none"
fi

validate_install_config
check_config_permissions "$CONFIG_SOURCE"

# ---------- 1. Cloudflare 预检 ----------
cloudflare_verify

# ---------- 2. 固定配置文件位置与运行脚本 ----------
CONFIG_TARGET="/etc/acme-dns/config.env"
INSTALL_DIR="/opt/acme-dns-automation"

install -d -m 700 /etc/acme-dns
if [[ "$(readlink -f "$CONFIG_SOURCE")" != "$(readlink -f "$CONFIG_TARGET")" ]]; then
  install -m 600 "$CONFIG_SOURCE" "$CONFIG_TARGET"
else
  chmod 600 "$CONFIG_TARGET"
fi
log "配置文件：$CONFIG_TARGET（权限 600）"

install -d -m 755 "$INSTALL_DIR" "$INSTALL_DIR/lib"
if [[ "$SCRIPT_DIR" != "$INSTALL_DIR" ]]; then
  install -m 755 "$SCRIPT_DIR/install.sh" "$INSTALL_DIR/install.sh"
  install -m 755 "$SCRIPT_DIR/renew.sh" "$INSTALL_DIR/renew.sh"
  install -m 755 "$SCRIPT_DIR/check.sh" "$INSTALL_DIR/check.sh"
  install -m 644 "$SCRIPT_DIR/lib/common.sh" "$INSTALL_DIR/lib/common.sh"
fi
log "运行脚本：$INSTALL_DIR"

# ---------- 3. 安装 acme.sh ----------
ACME_BIN="${ACME_HOME%/}/acme.sh"
if [[ -x "$ACME_BIN" ]]; then
  log "已检测到 acme.sh：$ACME_BIN"
else
  log "安装 acme.sh 到 $ACME_HOME ..."
  if ! curl -fsSL --max-time 120 https://get.acme.sh | sh -s "email=$ACME_EMAIL" --home "$ACME_HOME" --nocron; then
    die "acme.sh 安装失败。请检查到 GitHub 的网络连通性；也可以先手动把 acme.sh 安装到 $ACME_HOME 后重试"
  fi
  [[ -x "$ACME_BIN" ]] || die "acme.sh 安装完成后未找到 $ACME_BIN，请检查 ACME_HOME 配置"
  log "acme.sh 安装完成（未安装其内置 cron，续期由本项目统一调度）"
fi

# ---------- 4. 通过 Cloudflare DNS-01 申请证书 ----------
export_cf_credentials
log "开始申请证书：${DOMAIN_LIST[*]}"

issue_cmd=(
  "$ACME_BIN" --issue
  --home "$ACME_HOME"
  --server "$SERVER"
  --dns dns_cf
  --keylength "$KEYLENGTH"
)
if is_yes "$STAGING"; then
  issue_cmd+=(--staging)
  warn "本次使用 staging 测试环境，签发的证书不被浏览器信任"
fi
if is_yes "$FORCE_ISSUE"; then
  issue_cmd+=(--force)
fi
for d in "${DOMAIN_LIST[@]}"; do
  issue_cmd+=(-d "$d")
done

rc=0
"${issue_cmd[@]}" || rc=$?
if [[ $rc -eq 2 ]]; then
  log "证书仍在有效期内且域名未变化，跳过本次签发"
elif [[ $rc -ne 0 ]]; then
  die "证书签发失败（acme.sh 退出码 $rc）。可加上 --staging 先验证；常见原因：Cloudflare 权限/Zone ID、DNS 解析或 CA 频率限制"
fi

# ---------- 5. 安装证书到目标路径，并登记续期重载命令 ----------
log "安装证书到 $CERT_DIR ..."
if [[ ! -d "$CERT_DIR" ]]; then
  install -d -m "$CERT_DIR_MODE" "$CERT_DIR"
fi

install_cmd=(
  "$ACME_BIN" --install-cert
  -d "$MAIN_DOMAIN"
  --home "$ACME_HOME"
  --key-file "$CERT_DIR/$KEY_FILE"
  --fullchain-file "$CERT_DIR/$FULLCHAIN_FILE"
)
if [[ -n "$CA_FILE" ]]; then
  install_cmd+=(--ca-file "$CERT_DIR/$CA_FILE")
fi
if [[ -n "$RELOAD_CMD" ]]; then
  install_cmd+=(--reloadcmd "$RELOAD_CMD")
fi

rc=0
(
  umask 077
  "${install_cmd[@]}"
) || rc=$?
if [[ $rc -ne 0 ]]; then
  die "证书安装失败（acme.sh 退出码 $rc）"
fi

chmod "$KEY_FILE_MODE" "$CERT_DIR/$KEY_FILE"
chmod "$FULLCHAIN_FILE_MODE" "$CERT_DIR/$FULLCHAIN_FILE"
if [[ -n "$CA_FILE" && -f "$CERT_DIR/$CA_FILE" ]]; then
  chmod "$CA_FILE_MODE" "$CERT_DIR/$CA_FILE"
fi

if [[ -n "$CERT_OWNER" || -n "$CERT_GROUP" ]]; then
  owner_spec="${CERT_OWNER}"
  if [[ -n "$CERT_GROUP" ]]; then
    owner_spec="${owner_spec}:${CERT_GROUP}"
  fi
  for f in "$CERT_DIR/$KEY_FILE" "$CERT_DIR/$FULLCHAIN_FILE"; do
    chown "$owner_spec" "$f"
  done
  if [[ -n "$CA_FILE" && -f "$CERT_DIR/$CA_FILE" ]]; then
    chown "$owner_spec" "$CERT_DIR/$CA_FILE"
  fi
fi

[[ -s "$CERT_DIR/$KEY_FILE" ]] || die "私钥文件不存在或为空：$CERT_DIR/$KEY_FILE"
[[ -s "$CERT_DIR/$FULLCHAIN_FILE" ]] || die "证书链文件不存在或为空：$CERT_DIR/$FULLCHAIN_FILE"

log "证书已安装：$CERT_DIR/$FULLCHAIN_FILE"
openssl x509 -in "$CERT_DIR/$FULLCHAIN_FILE" -noout -subject -issuer -dates | sed 's/^/  /'

# ---------- 6. 配置自动续期调度 ----------
have_systemd() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

disable_systemd_schedule() {
  if [[ -f /etc/systemd/system/acme-dns-renew.timer || -f /etc/systemd/system/acme-dns-renew.service ]]; then
    if have_systemd; then
      systemctl disable --now acme-dns-renew.timer >/dev/null 2>&1 || true
    fi
    rm -f /etc/systemd/system/acme-dns-renew.timer /etc/systemd/system/acme-dns-renew.service
    if have_systemd; then
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    log "已移除旧的 acme-dns systemd timer"
  fi
}

setup_logrotate() {
  install -d -m 700 "$LOG_DIR"
  if [[ -d /etc/logrotate.d ]]; then
    cat >/etc/logrotate.d/acme-dns <<EOF
$LOG_DIR/*.log {
    weekly
    rotate 8
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
    chmod 644 /etc/logrotate.d/acme-dns
  fi
}

remove_builtin_acme_cron() {
  local current_cron=""
  if command -v crontab >/dev/null 2>&1; then
    current_cron="$(crontab -l 2>/dev/null || true)"
  fi
  if [[ "$current_cron" == *"acme.sh --cron"* ]]; then
    if "$ACME_BIN" --uninstall-cronjob --home "$ACME_HOME" >/dev/null 2>&1; then
      log "已移除 acme.sh 内置续期 cron，统一由本项目的调度触发"
    else
      warn "检测到 acme.sh 内置 cron，但移除失败；它可能与本项目调度重复运行（--cron 本身是幂等的）"
    fi
  fi
}

install_systemd_schedule() {
  local on_calendar
  printf -v on_calendar '%02d:%02d:00' "$RENEW_HOUR" "$RENEW_MINUTE"

  rm -f /etc/cron.d/acme-dns-renew

  cat >/etc/systemd/system/acme-dns-renew.service <<EOF
[Unit]
Description=Renew acme.sh DNS certificates
Documentation=https://github.com/acmesh-official/acme.sh
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$BASH_BIN $INSTALL_DIR/renew.sh --config $CONFIG_TARGET
EOF

  cat >/etc/systemd/system/acme-dns-renew.timer <<EOF
[Unit]
Description=Daily renewal check for acme.sh DNS certificates

[Timer]
OnCalendar=*-*-* $on_calendar
RandomizedDelaySec=$RENEW_RANDOM_DELAY
Persistent=true
Unit=acme-dns-renew.service

[Install]
WantedBy=timers.target
EOF

  chmod 644 /etc/systemd/system/acme-dns-renew.service /etc/systemd/system/acme-dns-renew.timer
  systemctl daemon-reload || die "systemctl daemon-reload 失败"
  systemctl enable acme-dns-renew.timer >/dev/null || die "启用 acme-dns-renew.timer 失败"
  systemctl restart acme-dns-renew.timer || die "启动 acme-dns-renew.timer 失败"
  systemctl is-active --quiet acme-dns-renew.timer || die "acme-dns-renew.timer 未处于 active 状态"

  log "已启用 systemd timer：每天 $(printf '%02d:%02d' "$RENEW_HOUR" "$RENEW_MINUTE") 检查续期（随机延迟 ${RENEW_RANDOM_DELAY}s）"
}

install_cron_schedule() {
  [[ -d /etc/cron.d ]] || die "/etc/cron.d 不存在，无法安装 cron 任务；请改用 SCHEDULER=systemd 或安装 cron"

  disable_systemd_schedule
  setup_logrotate

  cat >/etc/cron.d/acme-dns-renew <<EOF
# 由 acme-dns-automation 自动生成，请勿手工修改
SHELL=$BASH_BIN
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$RENEW_MINUTE $RENEW_HOUR * * * root $BASH_BIN $INSTALL_DIR/renew.sh --config $CONFIG_TARGET >> $LOG_DIR/renew.log 2>&1
EOF
  chmod 644 /etc/cron.d/acme-dns-renew

  if have_systemd; then
    if ! systemctl is-active --quiet cron 2>/dev/null && ! systemctl is-active --quiet crond 2>/dev/null; then
      systemctl enable --now cron >/dev/null 2>&1 ||
        systemctl enable --now crond >/dev/null 2>&1 ||
        warn "cron 服务似乎未运行，请确认 cron/crond 已启动，否则续期不会自动执行"
    fi
  else
    if ! pgrep -x cron >/dev/null 2>&1 && ! pgrep -x crond >/dev/null 2>&1; then
      warn "cron 服务似乎未运行，请确认 cron/crond 已启动，否则续期不会自动执行"
    fi
  fi

  log "已安装 cron 任务：每天 $(printf '%02d:%02d' "$RENEW_HOUR" "$RENEW_MINUTE") 检查续期（/etc/cron.d/acme-dns-renew）"
}

setup_schedule() {
  local chosen="$SCHEDULER"

  if [[ "$chosen" == "auto" ]]; then
    if have_systemd; then
      chosen="systemd"
    elif command -v crontab >/dev/null 2>&1 && [[ -d /etc/cron.d ]]; then
      chosen="cron"
    else
      chosen="none"
    fi
  fi

  case "$chosen" in
    none)
      log "未安装自动续期调度（SCHEDULER=none 或系统没有可用的 systemd/cron）"
      if [[ "$SCHEDULER" == "auto" ]]; then
        warn "请手动设置定时任务，定期运行：$INSTALL_DIR/renew.sh --config $CONFIG_TARGET"
      fi
      return 0
      ;;
    systemd)
      have_systemd || die "配置为 SCHEDULER=systemd，但系统未运行 systemd"
      install -d -m 700 "$LOG_DIR"
      setup_logrotate
      install_systemd_schedule
      remove_builtin_acme_cron
      ;;
    cron)
      install_cron_schedule
      remove_builtin_acme_cron
      ;;
    *)
      die "未知调度器：$chosen"
      ;;
  esac
}

setup_schedule

# ---------- 7. 用真实的续期入口做一次冒烟检查（应显示“无需续期”） ----------
log "执行一次续期检查，验证配置与续期脚本 ..."
rc=0
"$INSTALL_DIR/renew.sh" --config "$CONFIG_TARGET" || rc=$?
if [[ $rc -ne 0 ]]; then
  die "续期脚本执行失败（退出码 $rc）；请查看上面的输出"
fi

log "全部完成。"
log "  - 证书文件：$CERT_DIR/$FULLCHAIN_FILE"
log "  - 私钥文件：$CERT_DIR/$KEY_FILE"
log "  - 配置文件：$CONFIG_TARGET"
log "  - 状态检查：$INSTALL_DIR/check.sh --config $CONFIG_TARGET"
log "  - 手动续期：$INSTALL_DIR/renew.sh --config $CONFIG_TARGET"
