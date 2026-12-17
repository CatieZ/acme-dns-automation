# acme-dns-automation

基于 [acme.sh](https://github.com/acmesh-official/acme.sh) 的 **Cloudflare DNS-01 证书申请 / 安装 / 自动续期** 封装。

仓库地址：<https://github.com/CatieZ/acme-dns-automation>

把“手动 export 变量、手动跑 `--issue`、手动 `--install-cert`、手动加 cron”这些步骤收敛成一份配置和一个安装命令：

```bash
sudo ./install.sh
```

之后由 systemd timer（或 cron）每天触发 acme.sh 检查续期，真正续期成功后自动执行配置里的重载命令。

## 一键脚本

在目标 Linux 服务器上执行一条命令，脚本会下载本仓库，只询问 3 项信息，然后自动完成全部安装：

```bash
curl -fsSL https://raw.githubusercontent.com/CatieZ/acme-dns-automation/main/oneclick.sh | sudo bash
```

交互内容：

1. 域名列表（空格分隔，第一个为主域名）
2. ACME 邮箱
3. Cloudflare API Token（输入不回显；需含 `区域:读取` + `DNS:编辑`）

其余全部使用默认值：

- 自动用 Token + 域名查询 Zone ID，不需要你手动填 Account ID / Zone ID
- 证书目录：`/etc/acme-dns/certs`
- 续期重载命令：留空（不重载）
- 调度：自动选择 systemd timer 或 cron
- 使用 Let's Encrypt 正式环境（要测试可设 `STAGING=yes`）

> 不需要 Nginx：DNS-01 只通过 Cloudflare API 验证域名，不依赖任何 Web 服务。之后接入服务时，在 `/etc/acme-dns/config.env` 里设置 `CERT_DIR` / `RELOAD_CMD` 并重跑 `install.sh` 即可。

> 脚本通过 `/dev/tty` 读取交互输入，所以 `curl | sudo bash` 这种管道方式也能正常提问。Token 不会出现在命令行参数或脚本日志里。

需要非交互运行时，可以先用环境变量提供必需值，再执行脚本（例如由 Ansible/CI 调用）：

```bash
export DOMAINS="example.com www.example.com *.example.com"
export ACME_EMAIL="you@example.com"
export CF_Token="..."

# 可选覆盖，不设置就用默认值
# export CERT_DIR="/etc/acme-dns/certs"
# export RELOAD_CMD=""    # 有服务需要重载时再填，例如 systemctl reload caddy
# export STAGING="no"

# 已经下载脚本，或使用 sudo -E 保留环境变量
curl -fsSL https://raw.githubusercontent.com/CatieZ/acme-dns-automation/main/oneclick.sh -o /tmp/oneclick.sh
sudo -E bash /tmp/oneclick.sh
```

> ⚠️ 密钥放环境变量时要注意 sudo 是否保留环境、以及 shell history / 进程环境的可见性；生产环境建议用交互方式输入，或直接用仓库里的 `install.sh` + 配置文件。

## 功能

- Cloudflare API Token（推荐）或 Global API Key 自动增删 `_acme-challenge` TXT 记录，支持泛域名 `*.example.com`
- 一份 `config.env` 管域名、凭证、证书输出路径、重载命令、续期时间
- 安装前预检 Cloudflare 凭证与 Zone/Account 权限，失败信息明确
- 自动安装 acme.sh（`--nocron`）并登记 `--install-cert` 的 key / fullchain / ca 和 `--reloadcmd`
- 自动配置 systemd timer，或退化为 `/etc/cron.d`（`SCHEDULER=auto`）
- `renew.sh` 带并发锁，把 acme.sh 的退出码 `2`（无需续期）视为正常
- `check.sh` 检查有效期、SAN、私钥匹配、续期调度状态，剩余天数低于阈值时返回非 0，方便接监控
- 凭证不进命令行参数：写进权限 600 的配置，续期时由脚本 export 给 acme.sh；调用 Cloudflare 预检时用临时 curl 配置文件传 header

## 文件

| 文件 | 作用 |
| --- | --- |
| `oneclick.sh` | 从 GitHub 下载源码 + 交互式收集配置 + 调用 `install.sh` 的一键脚本 |
| `config.env.example` | 配置模板，复制成 `config.env` 后填写 |
| `install.sh` | 一键安装：预检 → 安装 acme.sh → 签发 → 安装证书 → 注册重载 → 配置调度 |
| `renew.sh` | 续期入口，供 systemd/cron 调用，也可以手动执行 |
| `check.sh` | 证书与调度状态检查 |
| `lib/common.sh` | 公共函数：配置校验、Cloudflare 预检等 |

安装到服务器后：

| 路径 | 说明 |
| --- | --- |
| `/etc/acme-dns/config.env` | 实际生效的配置（600，root） |
| `/opt/acme-dns-automation/` | 运行脚本副本（systemd/cron 引用这里，源目录删掉也不影响） |
| `/root/.acme.sh/` | acme.sh 本体、账户信息、证书源文件和续期元数据 |
| 配置里的 `CERT_DIR` | 安装给服务使用的 key / fullchain / ca |
| `/etc/systemd/system/acme-dns-renew.{service,timer}` | 使用 systemd 时的调度单元 |
| `/etc/cron.d/acme-dns-renew` + `/var/log/acme-dns/renew.log` | 使用 cron 时的调度与日志（安装 logrotate） |

## 服务器要求

- Linux，root（`sudo`）运行
- `bash`、`curl`、`openssl`、coreutils
- 系统运行 systemd，或安装并启动 cron（`SCHEDULER=auto` 会按此选择）
- 域名 DNS 托管在 Cloudflare，且服务器能访问 Cloudflare API 和 ACME CA

## 1. 准备 Cloudflare API Token

1. 登录 [Cloudflare Dashboard](https://dash.cloudflare.com/) → 右上角头像 → **My Profile → API Tokens → Create Token**。
2. 选 **Edit zone DNS** 模板，或自建 Token，并确保同时有这两项权限：
   - `区域 → 读取`（`Zone → Zone → Read`）：acme.sh 和本脚本需要查询域名所在的 Zone；
   - `DNS → 编辑`（`Zone → DNS → Edit`）：自动增删 `_acme-challenge` TXT 记录。
   - Zone Resources：只选需要签发的域名（最小权限）。例如只签 `torrentocean.org` 就只包含 `torrentocean.org`。
3. 复制生成的 Token，填入 `CF_Token`。
4. 打开该域名的 **Overview** 页面，右下角 **API** 区域复制 **Zone ID** 或 **Account ID**。  
   acme.sh 的 `dns_cf` 用 Token 时要求同时有 `CF_Zone_ID` 或 `CF_Account_ID`：**只操作单个 Zone（或 Token 只授权了一个区域）时建议填 `CF_Zone_ID`**；同一账号下多个 Zone 用 `CF_Account_ID`。两者填一个即可，都填时脚本预检优先用 `CF_Zone_ID`。
5. 不推荐 Global API Key；如果只能用，设置 `CF_Key` + `CF_Email` 并留空 `CF_Token`。

> 如果 Token 启用了 Client IP Filtering，记得放行这台服务器的出口 IP。

## 2. 上传并填写配置

```bash
# 在本地把整个目录传到服务器，例如：
scp -r acme-dns-automation root@your-server:/root/

ssh root@your-server
cd /root/acme-dns-automation
chmod +x install.sh renew.sh check.sh
cp config.env.example config.env
chmod 600 config.env
vi config.env
```

最少要改：

```bash
DOMAINS="example.com www.example.com *.example.com"  # 第一个必须是非泛域名
ACME_EMAIL="you@example.com"                        # 真实邮箱，接收到期提醒
CF_Token="..."
CF_Account_ID="..."                                 # 或 CF_Zone_ID；两者填一个
CERT_DIR="/etc/acme-dns/certs"                      # 服务实际读取证书的目录；没有服务就保持默认
KEY_FILE="privkey.pem"
FULLCHAIN_FILE="fullchain.pem"
CA_FILE="chain.pem"
RELOAD_CMD=""                                       # 留空=不重载；接入服务后填例如 systemctl reload caddy
```

⚠️ 只有第一个域名是主域名（`--install-cert -d` 用它定位证书），其余域名作为 SAN。泛域名放后面即可。

**没有 Nginx / 还没接服务**：这完全没问题。DNS-01 验证不需要 Web 服务，也不要求 80/443 端口。先用默认的 `CERT_DIR="/etc/acme-dns/certs"` 和 `RELOAD_CMD=""` 把证书签下来并自动续期；以后服务需要证书时，把 `CERT_DIR` 改成该服务的证书目录、`RELOAD_CMD` 改成它自己的重载命令（如 Caddy 的 `systemctl reload caddy`、Apache 的 `systemctl reload apache2`、OpenVPN 的 `systemctl restart openvpn-server@server`），再重跑 `sudo ./install.sh`。

## 3. 安装

建议先用 staging 验证一遍流程（证书不会被浏览器信任）：

```bash
sudo ./install.sh --staging
```

staging 成功后签发正式证书并完成调度安装：

```bash
sudo ./install.sh --force
```

或者直接一步：

```bash
sudo ./install.sh
```

install.sh 会依次：

1. 校验配置、Cloudflare 凭证和 Zone/Account 访问权限
2. 把配置安装到 `/etc/acme-dns/config.env`（600），把脚本安装到 `/opt/acme-dns-automation/`
3. 在 `ACME_HOME`（默认 `/root/.acme.sh`）安装 acme.sh，不安装其内置 cron
4. 运行 `acme.sh --issue --dns dns_cf ...`（Cloudflare 自动加/删 TXT）
5. 运行 `acme.sh --install-cert` 把证书写到 `CERT_DIR`，并把 `RELOAD_CMD` 登记到证书续期配置里
6. 安装 systemd timer 或 cron 调度（旧类型的本项目调度会被清理）
7. 手动跑一次 `renew.sh` 做冒烟测试（应输出“无需续期”）

常用选项：

```bash
sudo ./install.sh --config /path/to/config.env   # 指定配置
sudo ./install.sh --force                        # 本次强制重签
sudo ./install.sh --staging                      # 本次走 staging
sudo ./install.sh --no-schedule                  # 只签发/安装，不改调度
```

## 4. 日常操作

```bash
# 查看状态（剩余天数不足 WARN_DAYS 会返回 1）
sudo /opt/acme-dns-automation/check.sh --config /etc/acme-dns/config.env

# 手动触发续期检查
sudo /opt/acme-dns-automation/renew.sh --config /etc/acme-dns/config.env

# 看 systemd 日志
journalctl -u acme-dns-renew.service -n 100 --no-pager

# 看 cron 日志
tail -n 100 /var/log/acme-dns/renew.log

# 看定时器下次触发时间
systemctl list-timers acme-dns-renew.timer
```

> 一份配置对应一组证书（一个主域名 + 若干 SAN/泛域名），使用一个 reload 命令。如果需要多张互相独立、分别重载不同服务的证书，需要按证书组拆分部署（或后续扩展为多配置）。

### 改域名 / 改证书路径 / 改重载命令

编辑 `/etc/acme-dns/config.env`，然后重跑：

```bash
sudo /opt/acme-dns-automation/install.sh --config /etc/acme-dns/config.env
```

域名变化时 acme.sh 通常会重新签发；若输出 `Skip`，加 `--force` 再跑一次。

### 切换到 cron 或 systemd

修改 `/etc/acme-dns/config.env` 里的 `SCHEDULER`（`auto|systemd|cron|none`），重跑 `install.sh`。重跑会替换本项目自己的调度，不会动其他 cron 任务。

## 5. 自动续期细节

- acme.sh 默认在证书剩余约 30 天时续期；本项目每天触发一次 `--cron` 检查。
- 只有真正续期成功后 acme.sh 才会执行登记的 `RELOAD_CMD`；证书安装时也会执行一次。
- systemd timer：`OnCalendar=*-*-* RENEW_HOUR:RENEW_MINUTE:00` + `RandomizedDelaySec` + `Persistent=true`。
- cron：`/etc/cron.d/acme-dns-renew`，每日固定时间执行并追加日志，logrotate 每周轮转保留 8 份。
- 续期凭证来自 `/etc/acme-dns/config.env`；acme.sh 也会把用过的凭证保存到 `/root/.acme.sh/account.conf`（600）供其自身续期使用。这两个文件都要保护好。

## 6. 故障排查

| 现象 | 排查方向 |
| --- | --- |
| `Cloudflare 凭证/资源范围校验失败` | Token 是否过期、是否同时勾选了 `区域 → 读取`（`Zone → Zone → Read`）和 `DNS → 编辑`（`Zone → DNS → Edit`）、Zone Resources 是否包含该域名、`CF_Zone_ID`/`CF_Account_ID` 是否填对、服务器出口 IP 是否被 Token 的 IP 过滤拦截 |
| 签发慢或失败，报 DNS 验证问题 | 先确认域名 NS 确实指向 Cloudflare；换公共 DNS 解析器等待 TXT 生效；`dig TXT _acme-challenge.example.com`；重试即可，acme.sh 会自动清理失败残留记录 |
| 泛域名失败 | 确认用 DNS-01（本脚本固定 `--dns dns_cf`），且 Cloudflare Token 对主 Zone 有编辑权限 |
| `Too many certificates` / 频率限制 | 用 `--staging` 调试；正式环境降低 `--force` 使用频率；检查是否有重复的 cron 在跑 `acme.sh --cron` |
| 续期后服务仍是旧证书 | 确认 `RELOAD_CMD` 在服务器上手动可执行且退出码为 0；用 `check.sh` 看安装目录里的证书有效期；检查是否配置了错误的 `CERT_DIR` |
| 定时任务没执行 | systemd：`systemctl status acme-dns-renew.timer`、`journalctl -u acme-dns-renew.service`；cron：确认 cron/crond 服务在运行、`/etc/cron.d/acme-dns-renew` 权限 644、查看日志 |
| 提示缺少 `CF_Account_ID` / `CF_Zone_ID` | acme.sh 的 `dns_cf` 在使用 Token 时必须同时提供其一，不是本脚本额外要求 |

调试签发过程（注意 `--debug 3` 可能输出敏感信息，勿发到公开渠道）：

```bash
# 先加载真实配置的凭证再调试
sudo bash -c 'set -a; . /etc/acme-dns/config.env; set +a; /root/.acme.sh/acme.sh --issue --debug 2 --home "$ACME_HOME" --server "$SERVER" --dns dns_cf --keylength "$KEYLENGTH" -d example.com -d "*.example.com"'
```

## 安全建议

- `config.env`、`/etc/acme-dns/config.env`、`/root/.acme.sh/account.conf` 都按 `600` 保护，不要提交到仓库（本目录 `.gitignore` 已忽略 `config.env`）。
- Cloudflare Token 按域名最小授权，定期轮换；不要用 Global API Key。
- 私钥文件默认 600；若服务以非 root 用户运行，用 `CERT_OWNER` / `CERT_GROUP` 授权给该用户，不要把私钥改成 644。
- `check.sh` 可以接入外部监控（剩余天数不足返回 1）。

## 首次部署说明

这套脚本是在 Windows 工作区里编写，尚未在真实的 Linux 服务器 + 真实 Cloudflare 账号上跑过完整签发。上线前请先用 `sudo ./install.sh --staging` 在目标服务器验证一遍，再签发正式证书。

## 参考

- acme.sh 项目：<https://github.com/acmesh-official/acme.sh>
- acme.sh DNS API 文档（Cloudflare 部分，Token 需搭配 Account ID/Zone ID）：<https://github.com/acmesh-official/acme.sh/wiki/dnsapi#dns_cf>
- acme.sh 安装文档（`--home`、`--nocron` 等）：<https://github.com/acmesh-official/acme.sh/wiki/How-to-install>
