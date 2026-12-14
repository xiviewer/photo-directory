#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# photo-directory 管理面板（安装 / 更新 / 配置 / 反代 / 诊断 / 卸载）
#
#   一键进入菜单：
#     curl -fsSL https://raw.githubusercontent.com/xiviewer/photo-directory/main/install.sh | sudo bash
#     sudo bash install.sh
#
#   装好之后：任意目录输入 ptd 回到本菜单
#
#   指定动作（不进菜单）：
#     sudo bash install.sh --install        安装或重新配置
#     sudo bash install.sh --update         拉取最新代码并重启
#     sudo bash install.sh --status         查看状态
#     sudo bash install.sh --logs           看日志
#     sudo bash install.sh --config         改配置
#     sudo bash install.sh --caddy          配反向代理
#     sudo bash install.sh --diagnose       诊断公网访问 / 证书
#     sudo bash install.sh --uninstall      卸载
#
#   全自动（CI / 脚本安装）：
#     sudo NONINTERACTIVE=1 REPO_URL=git@github.com:xiviewer/photo-directory.git \
#          ROOT_DIR=/home/photos PORT=8787 MOUNT_MODE=1 SITE_TITLE=相册 \
#          CADDY_MODE=none bash install.sh --install
#
# 仓库地址默认 https://github.com/xiviewer/photo-directory.git，安装时不询问；
# 要换仓库 / 分支：sudo REPO_URL=... BRANCH=... bash install.sh --install
#
# 环境变量：REPO_URL BRANCH ROOT_DIR PORT SITE_TITLE MOUNT_MODE(1|2) BASE_PATH
#           SERVICE_USER CADDY_MODE(none|subdomain|subpath) DOMAIN
#           APP_DIR ENV_FILE UNIT_DIR STATE_FILE SYSTEMCTL CADDYFILE CADDY_BIN
# ---------------------------------------------------------------------------
set -Eeuo pipefail

# 默认仓库（换账号 / 换仓库名改这两行即可）
GH_OWNER=${GH_OWNER:-xiviewer}
GH_REPO=${GH_REPO:-photo-directory}
DEFAULT_REPO_URL=${DEFAULT_REPO_URL:-https://github.com/$GH_OWNER/$GH_REPO.git}

APP_DIR=${APP_DIR:-/opt/photo-directory}
ENV_FILE=${ENV_FILE:-/etc/photo-directory.env}
STATE_FILE=${STATE_FILE:-/etc/photo-directory.state}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
UNIT_FILE=$UNIT_DIR/photo-directory.service
SYSTEMCTL=${SYSTEMCTL:-systemctl}
CADDY_BIN=${CADDY_BIN:-caddy}
CADDYFILE=${CADDYFILE:-/etc/caddy/Caddyfile}
CADDY_SERVICE=${CADDY_SERVICE:-caddy}
MARK_BEGIN='# >>> photo-directory >>>'
MARK_END='# <<< photo-directory <<<'

SERVICE_NAME=photo-directory
BIN_DIR=${BIN_DIR:-/usr/local/bin}
CMD_NAME=${CMD_NAME:-ptd}
CMD_FILE=$BIN_DIR/$CMD_NAME
NONINTERACTIVE=${NONINTERACTIVE:-0}
TMP_DIR=$(mktemp -d)
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")
if [[ ! -f "$SCRIPT_DIR/deploy.sh" ]]; then SCRIPT_DIR=""; fi

if [[ -t 1 ]]; then
  B=$'\033[1;36m'; G=$'\033[1;32m'; Y=$'\033[1;33m'; R=$'\033[1;31m'; D=$'\033[2m'; N=$'\033[0m'
else
  B=''; G=''; Y=''; R=''; D=''; N=''
fi
log()  { printf '%s==>%s %s\n' "$B" "$N" "$*"; }
ok()   { printf '%s ✔ %s%s\n' "$G" "$*" "$N"; }
warn() { printf '%s ! %s%s\n' "$Y" "$*" "$N"; }
die()  { printf '%s ✘ %s%s\n' "$R" "$*" "$N" >&2; exit 1; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

usage() {
  sed -n '3,26p' "${BASH_SOURCE[0]:-$0}" | sed -e 's/^# \{0,1\}//' -e '/^-\{3,\}$/d'
}

# --------------------------------------------------------------- 交互原语 ----
# 探测一次输入来源：curl|bash 时 stdin 是脚本本身，必须读 /dev/tty
HAVE_TTY=0; TTY_IS_STDIN=0
if [[ -t 0 ]]; then
  HAVE_TTY=1; TTY_IS_STDIN=1
elif ( : </dev/tty ) 2>/dev/null; then
  HAVE_TTY=1
fi

_read() {
  local __ans=''
  if (( HAVE_TTY )); then
    if (( TTY_IS_STDIN )); then read -r __ans || true; else read -r __ans </dev/tty || true; fi
  else
    read -r __ans || true
  fi
  printf '%s' "$__ans"
}

prompt() { # 变量名 提示 [默认值]
  local __var=$1 __text=$2 __def=${3-} __ans=''
  if (( NONINTERACTIVE )); then printf -v "$__var" '%s' "$__def"; return 0; fi
  if [[ -n $__def ]]; then printf '  %s [%s]: ' "$__text" "$__def"
  else printf '  %s: ' "$__text"; fi
  __ans=$(_read)
  printf -v "$__var" '%s' "${__ans:-$__def}"
}

confirm() { # 提示 [默认 y|n]
  local __text=$1 __def=${2:-y} __ans=''
  if (( NONINTERACTIVE )); then [[ $__def == y ]]; return; fi
  printf '  %s [%s]: ' "$__text" "$__def"
  __ans=$(_read)
  __ans=${__ans:-$__def}
  [[ $__ans =~ ^[Yy]$ ]]
}

dep_line() { # 装之前把依赖现状列出来，让人知道要装什么、不会装什么
  local node_v git_v caddy_v
  node_v=$(command -v node >/dev/null 2>&1 && node -v || echo '未安装')
  git_v=$(command -v git >/dev/null 2>&1 && echo 有 || echo 无)
  caddy_v=$(command -v "${CADDY_BIN:-caddy}" >/dev/null 2>&1 && echo 有 || echo 无)
  printf '  %s依赖：node %s · git %s · caddy %s（git 不需要；caddy 只在你要反代时才装）%s\n' \
    "${D:-}" "$node_v" "$git_v" "$caddy_v" "${N:-}"
}

pause() { # 动作结束后停一下，别让菜单刷走输出
  (( NONINTERACTIVE )) && return 0
  printf '\n  %s按回车返回菜单…%s ' "$D" "$N"
  _read >/dev/null
}

# -------------------------------------------------------------------- 环境 ----
detect_os() {
  OS_ID=''; OS_LIKE=''
  if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    OS_ID=${ID:-}
    OS_LIKE=${ID_LIKE:-}
  fi
  case " ${OS_ID:-} ${OS_LIKE:-} " in
    *debian*|*ubuntu*) PKG=apt ;;
    *rhel*|*centos*|*fedora*|*rocky*|*almalinux*) PKG=dnf ;;
    *) PKG=unknown ;;
  esac
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

# 取代码不依赖 git：优先下载仓库快照（curl 或 wget + tar，两者基本都在）
tarball_url() { # 仓库地址 分支
  local u=$1 b=$2 path
  case $u in
    *github.com[:/]*)
      path=${u#*github.com}; path=${path#:}; path=${path#/}; path=${path%.git}
      printf 'https://codeload.github.com/%s/tar.gz/refs/heads/%s' "$path" "$b" ;;
    *) return 1 ;;
  esac
}

fetch_code() { # 目标目录：下载仓库快照并解包（不需要 git）
  local dest=$1 url tgz=$TMP_DIR/src.tar.gz
  url=$(tarball_url "$REPO_URL" "${BRANCH:-main}") || { warn "只支持 GitHub 仓库的快照下载"; return 1; }
  log "下载代码快照（不需要 git）：$url"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 180 "$url" -o "$tgz" || { warn "下载失败"; return 1; }
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$tgz" "$url" || { warn "下载失败"; return 1; }
  else
    warn "curl 和 wget 都没有，无法下载代码"
    return 1
  fi
  mkdir -p "$dest"
  tar -xzf "$tgz" -C "$dest" --strip-components=1 || { warn "解包失败"; return 1; }
  rm -f "$tgz"
}

node_ok() {
  command -v node >/dev/null 2>&1 || return 1
  local major
  major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
  [[ $major -ge 18 ]]
}

# PATH 里没有时，把常见的自定义安装位置找回来（nvm / /opt / /usr/local）
find_node() {
  local c
  for c in /usr/local/bin/node /opt/node/bin/node /usr/local/node/bin/node /snap/bin/node \
           "$HOME"/.nvm/versions/node/*/bin/node /root/.nvm/versions/node/*/bin/node; do
    [[ -x $c ]] || continue
    if "$c" -e 'process.exit(process.versions.node.split(".")[0]>=18?0:1)' 2>/dev/null; then
      printf '%s' "$c"; return 0
    fi
  done
  return 1
}

ensure_node() {
  if node_ok; then ok "Node.js $(node -v)（已存在，不安装）"; return 0; fi
  local alt
  if alt=$(find_node); then
    export PATH="$(dirname "$alt"):$PATH"
    ok "Node.js $("$alt" -v)（复用已有安装 $alt）"
    return 0
  fi
  warn "需要 Node.js 18+，本机找不到"
  echo "  三种办法，按需选："
  echo "    1) 装发行版自带的 nodejs 包（不新增第三方源，可能版本偏旧）"
  echo "    2) 加 NodeSource 源装 Node.js 20（会新增 apt 源和密钥）"
  echo "    3) 先不装，我自己装（脚本退出）"
  local sel='1'
  if (( NONINTERACTIVE )); then
    warn "非交互模式下默认不安装，请先自行装好 Node.js 18+"
    die "缺少 Node.js"
  fi
  prompt sel "选择" "1"
  case $sel in
    1)
      if [[ $PKG == apt ]]; then
        apt_install nodejs || warn "发行版安装失败"
      elif [[ $PKG == dnf ]]; then
        dnf install -y -q nodejs || warn "发行版安装失败"
      else
        die "未知发行版，请手动安装 Node.js 18+"
      fi
      if node_ok; then ok "Node.js $(node -v)"; return 0; fi
      warn "发行版给的版本太旧（$(command -v node >/dev/null 2>&1 && node -v || echo 无)），需要 18+"
      confirm "改从 NodeSource 装 Node.js 20？（会新增 apt 源和密钥）" n \
        || die "需要 Node.js 18+，装好后重跑即可"
      curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null
      apt_install nodejs
      node_ok || die "Node.js 安装失败"
      ok "Node.js $(node -v)"
      return 0
      ;;
    2)
      if [[ $PKG != apt ]]; then
        die "请手动安装 Node.js 18+，例如：dnf module install nodejs:20"
      fi
      confirm "确认添加 NodeSource 源并安装 Node.js 20？" n || die "已取消"
      curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null
      apt_install nodejs
      node_ok || die "Node.js 安装失败"
      ok "Node.js $(node -v)"
      return 0
      ;;
    *) die "没有 Node.js 无法运行" ;;
  esac
  die "Node.js 仍不可用（需要 18+）"
}

install_caddy_unit() { # 单文件安装时补一个最小单元；已装过服务就不动
  [[ -f /etc/systemd/system/caddy.service ]] && return 0
  mkdir -p /etc/caddy
  [[ -f $CADDYFILE ]] || : > "$CADDYFILE"
  cat > /etc/systemd/system/caddy.service <<EOF
[Unit]
Description=Caddy
After=network.target network-online.target

[Service]
Type=notify
ExecStart=/usr/local/bin/caddy run --environ --config $CADDYFILE
ExecReload=/usr/local/bin/caddy reload --config $CADDYFILE --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
  $SYSTEMCTL daemon-reload
  $SYSTEMCTL enable caddy >/dev/null 2>&1 || true
  $SYSTEMCTL start caddy >/dev/null 2>&1 || true
}

install_caddy_binary() { # 单文件下载到 /usr/local/bin，不加 apt 源、不装额外包
  local arch tag url
  case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    armv7l) arch=armv7 ;;
    *) warn "不认识的架构：$(uname -m)"; return 1 ;;
  esac
  command -v tar >/dev/null 2>&1 || { warn "缺 tar，无法解包"; return 1; }
  command -v curl >/dev/null 2>&1 || { warn "缺 curl，无法下载"; return 1; }
  log "下载 Caddy 单文件（不添加 apt 源）"
  # 版本号：优先 releases/latest 的跳转地址（不受 API 限流影响），再退回 API
  tag=${CADDY_VERSION:-}
  if [[ -z $tag ]]; then
    tag=$(curl -fsSI --max-time 20 https://github.com/caddyserver/caddy/releases/latest 2>/dev/null \
          | tr -d '\r' | sed -n 's|^[Ll]ocation: .*/tag/v\(.*\)$|\1|p' | head -1)
  fi
  if [[ -z $tag ]]; then
    tag=$(curl -fsSL --max-time 20 https://api.github.com/repos/caddyserver/caddy/releases/latest 2>/dev/null \
          | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1)
  fi
  [[ -n $tag ]] || { warn "查不到 Caddy 版本号，可用 CADDY_VERSION=2.11.9 指定"; return 1; }
  url="https://github.com/caddyserver/caddy/releases/download/v$tag/caddy_${tag}_linux_${arch}.tar.gz"
  curl -fsSL --max-time 180 "$url" -o "$TMP_DIR/caddy.tar.gz" || { warn "下载失败：$url"; return 1; }
  tar -xzf "$TMP_DIR/caddy.tar.gz" -C "$TMP_DIR" caddy || { warn "解包失败"; return 1; }
  install -m 0755 "$TMP_DIR/caddy" /usr/local/bin/caddy || return 1
  ok "Caddy $(/usr/local/bin/caddy version 2>/dev/null | head -1)"
  install_caddy_unit
}

install_caddy_apt() {
  [[ $PKG != apt ]] && { warn "非 apt 系统，请参考 https://caddyserver.com/docs/install"; return 1; }
  confirm "添加 Caddy 官方 apt 源并安装？（会顺带装 gnupg、keyring 等小包）" n || return 1
  apt_install debian-keyring debian-archive-keyring apt-transport-https curl gnupg
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
    | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
    > /etc/apt/sources.list.d/caddy-stable.list
  apt_install caddy
  command -v "$CADDY_BIN" >/dev/null 2>&1 || return 1
  ok "Caddy $("$CADDY_BIN" version 2>/dev/null | head -1)"
}

ensure_caddy() {
  if command -v "$CADDY_BIN" >/dev/null 2>&1; then
    ok "Caddy 已安装（$("$CADDY_BIN" version 2>/dev/null | head -1)），不重复安装"
    return 0
  fi
  warn "本机没有 Caddy，反代可选三种做法："
  echo "    1) 下载官方单文件到 /usr/local/bin（不新增 apt 源，推荐）"
  echo "    2) 用 Caddy 官方 apt 源安装（会装 gnupg 等依赖）"
  echo "    3) 先不装，反代我自己配"
  local sel='3'
  if (( NONINTERACTIVE )); then warn "非交互模式不安装 Caddy"; return 1; fi
  prompt sel "选择" "1"
  case $sel in
    1) install_caddy_binary && return 0 ;;
    2) install_caddy_apt && return 0 ;;
  esac
  warn "未安装 Caddy"
  return 1
}

# -------------------------------------------------------------------- 状态 ----
is_installed() { [[ -f $UNIT_FILE ]]; }

env_get() { # 键 [默认值]
  local key=$1 def=${2-} val=''
  [[ -r $ENV_FILE ]] && val=$(awk -F= -v k="$key" '
    $1==k { sub(/^[^=]*=/,""); gsub(/^"|"$/,""); print; exit }' "$ENV_FILE" 2>/dev/null || true)
  printf '%s' "${val:-$def}"
}

load_env_defaults() {
  DEF_ROOT=$(env_get ROOT_DIR '')
  DEF_PORT=$(env_get PORT '')
  DEF_TITLE=$(env_get SITE_TITLE '')
  DEF_BASE=$(env_get BASE_PATH '')
}

load_state() {
  ST_USER=''; ST_REPO=''; ST_BRANCH=''; ST_DOMAIN=''; ST_MOUNT=''; ST_CADDY=''
  [[ -r $STATE_FILE ]] || return 0
  local k v
  while IFS='=' read -r k v; do
    case $k in
      SERVICE_USER) ST_USER=$v ;;
      REPO_URL)     ST_REPO=$v ;;
      BRANCH)       ST_BRANCH=$v ;;
      DOMAIN)       ST_DOMAIN=$v ;;
      MOUNT_MODE)   ST_MOUNT=$v ;;
      CADDY_MODE)   ST_CADDY=$v ;;
    esac
  done < "$STATE_FILE"
}

load_state_full() {
  load_state
  # 旧版安装没有 state 文件时，从 Caddyfile 的标记块反查域名
  if [[ -z ${ST_DOMAIN:-} ]]; then
    local d
    d=$(caddy_domain_from_block || true)
    if [[ -n $d ]]; then
      ST_DOMAIN=$d
      [[ -z ${ST_CADDY:-} || ${ST_CADDY} == none ]] && ST_CADDY=subdomain
    fi
  fi
  ST_BRANCH=${ST_BRANCH:-main}
  if [[ -z ${ST_MOUNT:-} ]]; then
    if [[ -n "$(env_get BASE_PATH '')" ]]; then ST_MOUNT=2; else ST_MOUNT=1; fi
  fi
}

save_state() {
  mkdir -p "$(dirname "$STATE_FILE")"
  cat > "$STATE_FILE" <<EOF
# photo-directory 安装记录（管理面板读写，手工编辑后请重跑 install.sh --config）
SERVICE_USER=${ST_USER:-}
REPO_URL=${ST_REPO:-}
BRANCH=${ST_BRANCH:-main}
DOMAIN=${ST_DOMAIN:-}
MOUNT_MODE=${ST_MOUNT:-1}
CADDY_MODE=${ST_CADDY:-none}
EOF
  chmod 644 "$STATE_FILE"
}

caddy_domain_from_block() {
  caddy_block_exists || return 0
  awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
    $0==b { f=1; next }
    $0==e { f=0 }
    f && $0 !~ /^[[:space:]]*#/ && NF { sub(/[[:space:]]*\{.*/, ""); print; exit }
  ' "$CADDYFILE"
}

service_active() { $SYSTEMCTL is-active --quiet "$SERVICE_NAME" 2>/dev/null; }

self_check() {
  local port base url i
  port=$(env_get PORT 8787); base=$(env_get BASE_PATH '')
  url="http://127.0.0.1:${port}${base}/"
  for i in 1 2 3 4 5; do
    if curl -fsS -o /dev/null -m 5 "$url" 2>/dev/null; then ok "自检通过 $url"; return 0; fi
    sleep 1
  done
  warn "自检失败：$url"
  printf '      %sjournalctl -u %s -n 50 --no-pager%s\n' "$D" "$SERVICE_NAME" "$N"
  return 1
}

restart_service() {
  $SYSTEMCTL daemon-reload
  $SYSTEMCTL enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  $SYSTEMCTL restart "$SERVICE_NAME"
  sleep 1
}

# ptd 命令：任意目录输入 ptd 都能回到这个菜单
install_cli() {
  mkdir -p "$BIN_DIR" 2>/dev/null || { warn "无法创建 $BIN_DIR，跳过 $CMD_NAME 命令"; return 1; }
  cat > "$CMD_FILE" <<EOF
#!/usr/bin/env bash
# $CMD_NAME — photo-directory 管理入口（由 install.sh 生成，重装会覆盖）
APP_DIR='$APP_DIR'
if [[ \${EUID:-\$(id -u)} -ne 0 ]]; then
  exec sudo bash "\$APP_DIR/install.sh" "\$@"
fi
exec bash "\$APP_DIR/install.sh" "\$@"
EOF
  chmod 755 "$CMD_FILE" || { warn "chmod 失败：$CMD_FILE"; return 1; }
  ok "命令行入口 $CMD_NAME → $CMD_FILE"
}

remove_cli() {
  [[ -f $CMD_FILE ]] || return 0
  rm -f "$CMD_FILE" && ok "已移除命令 $CMD_NAME"
}

# ------------------------------------------------------------------- Caddy ----
caddy_block_exists() {
  [[ -r $CADDYFILE ]] && grep -qF "$MARK_BEGIN" "$CADDYFILE"
}

remove_caddy_block() {
  caddy_block_exists || return 0
  local backup="$CADDYFILE.bak.$(date +%s)"
  cp -a "$CADDYFILE" "$backup" || { warn "备份失败：$backup"; return 1; }
  sed -i "\|^${MARK_BEGIN}$|,\|^${MARK_END}$|d" "$CADDYFILE" \
    || { cp -a "$backup" "$CADDYFILE"; warn "删除站点块失败，已回滚"; return 1; }
  if grep -qF "$MARK_BEGIN" "$CADDYFILE"; then
    cp -a "$backup" "$CADDYFILE"
    warn "删除后标记仍在，已回滚"
    return 1
  fi
  if ! "$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile >"$TMP_DIR/caddy.log" 2>&1; then
    cp -a "$backup" "$CADDYFILE"
    warn "删除后 Caddy 配置校验失败，已回滚"
    sed 's/^/      /' "$TMP_DIR/caddy.log"
    return 1
  fi
  ok "已移除 photo-directory 的 Caddy 站点块（备份：$backup）"
  $SYSTEMCTL reload "$CADDY_SERVICE" 2>/dev/null || $SYSTEMCTL restart "$CADDY_SERVICE" 2>/dev/null || true
}

apply_caddy_subdomain() {
  local domain=$1 port=$2 backup
  mkdir -p "$(dirname "$CADDYFILE")"
  if [[ ! -f $CADDYFILE ]]; then
    : > "$CADDYFILE" 2>/dev/null || { warn "无法创建 $CADDYFILE"; return 1; }
  fi
  if [[ ! -w $CADDYFILE ]]; then
    warn "没有写权限：$CADDYFILE"
    warn "先修一下权限再重试：sudo chown root:root $CADDYFILE && sudo chmod 644 $CADDYFILE"
    return 1
  fi

  backup="$CADDYFILE.bak.$(date +%s)"
  cp -a "$CADDYFILE" "$backup" || { warn "备份失败：$backup"; return 1; }

  # 去掉上一轮向导写入的站点块，避免同地址重复定义
  sed -i "\|^${MARK_BEGIN}$|,\|^${MARK_END}$|d" "$CADDYFILE" \
    || { cp -a "$backup" "$CADDYFILE"; warn "清理旧站点块失败，已回滚"; return 1; }
  # 清掉尾部空行，反复追加也不会越积越多
  sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$CADDYFILE" 2>/dev/null || true

  if [[ -s $CADDYFILE ]]; then
    printf '\n' >> "$CADDYFILE" \
      || { cp -a "$backup" "$CADDYFILE"; warn "写入 $CADDYFILE 失败，已回滚"; return 1; }
  fi
  if ! cat >> "$CADDYFILE" <<EOF
$MARK_BEGIN
$domain {
	encode zstd gzip
	reverse_proxy 127.0.0.1:$port
}
$MARK_END
EOF
  then
    cp -a "$backup" "$CADDYFILE"
    warn "写入 $CADDYFILE 失败，已回滚"
    return 1
  fi

  # 落盘确认：块真的写进去了才继续
  if ! grep -qF "$MARK_BEGIN" "$CADDYFILE" || ! grep -qF "$domain" "$CADDYFILE"; then
    cp -a "$backup" "$CADDYFILE"
    warn "写入后校验失败（找不到站点块），已回滚"
    return 1
  fi

  if ! "$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile >"$TMP_DIR/caddy.log" 2>&1; then
    cp -a "$backup" "$CADDYFILE"
    warn "Caddy 配置校验失败，已回滚："
    sed 's/^/      /' "$TMP_DIR/caddy.log"
    return 1
  fi
  ok "Caddy 配置校验通过（备份：$backup）"
  if ! $SYSTEMCTL reload "$CADDY_SERVICE" 2>/dev/null; then
    if ! $SYSTEMCTL restart "$CADDY_SERVICE" 2>/dev/null; then
      warn "Caddy 重载失败，手动执行：systemctl reload caddy"
      return 1
    fi
  fi
  ok "已配置 https://$domain/"
  return 0
}

print_caddy_subpath() {
  local domain=$1 port=$2 snippet="$TMP_DIR/snippet.txt"
  cat > "$snippet" <<EOF
$domain {
	# ↓ 把下面三行粘到该站点块内部，与其它 handle 并列
	handle /photos* {
		reverse_proxy 127.0.0.1:$port
	}
}
EOF
  echo
  sed 's/^/    /' "$snippet"
  echo
  warn "子路径模式不适合自动改已有站点块，请手动粘贴后执行："
  echo "      sudo caddy validate --config $CADDYFILE && sudo systemctl reload caddy"
  cp "$snippet" /root/photo-directory-caddy-snippet.txt 2>/dev/null || true
  echo "     （片段已另存：/root/photo-directory-caddy-snippet.txt）"
}

print_nginx_snippet() { # 域名 端口 子路径
  local domain=$1 port=$2 base=${3:-} snippet=$TMP_DIR/nginx.txt
  echo
  log "nginx 反代写法（不用装 Caddy）"
  if [[ -z $base ]]; then
    cat > "$snippet" <<EOF
server {
    listen 80;
    server_name $domain;

    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_buffering off;
    }
}
EOF
  else
    cat > "$snippet" <<EOF
# 粘到 $domain 已有的 server 块内部
location $base/ {
    proxy_pass http://127.0.0.1:$port$base/;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_buffering off;
}
EOF
  fi
  sed 's/^/    /' "$snippet"
  echo
  if [[ -z $base ]]; then
    echo "  用法：存成 /etc/nginx/conf.d/photo-directory.conf，然后"
  else
    echo "  用法：粘到上面那个域名已有的 server 块里，然后"
  fi
  echo "      sudo nginx -t && sudo systemctl reload nginx"
  echo "  证书：给这个 server 块配 443，或用 certbot / 面板自带的 SSL 签一张。"
  cp "$snippet" /root/photo-directory-nginx-snippet.txt 2>/dev/null || true
  echo "  （片段已另存：/root/photo-directory-nginx-snippet.txt）"
}

# -------------------------------------------------------------- 1) 安装流程 ----
do_deploy() { # 用当前全局变量跑一次 deploy.sh
  ensure_node
  local -a DEPLOY_ENV=(
    "APP_DIR=$APP_DIR" "ENV_FILE=$ENV_FILE" "UNIT_DIR=$UNIT_DIR" "SYSTEMCTL=$SYSTEMCTL"
    "ROOT_DIR=$ROOT_DIR" "PORT=$PORT" "SITE_TITLE=$SITE_TITLE" "BASE_PATH=$BASE_PATH"
    "SERVICE_USER=$SERVICE_USER" "FORCE_ENV=${FORCE_ENV:-1}" "QUIET_SUMMARY=1"
  )
  local script
  if [[ -n ${SRC_DIR:-} ]]; then
    script=$SRC_DIR/deploy.sh
    DEPLOY_ENV+=("SRC_DIR=$SRC_DIR")
    [[ -n ${REPO_URL:-} ]] && DEPLOY_ENV+=("REPO_URL=$REPO_URL")
  else
    script=$TMP_DIR/src/deploy.sh
    if ! fetch_code "$TMP_DIR/src"; then
      if command -v git >/dev/null 2>&1; then
        log "改用 git 克隆（本机已有 git）"
        GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "${BRANCH:-main}" "$REPO_URL" "$TMP_DIR/src" \
          || { warn "拉取失败。私有仓库请改用 SSH 地址或先配好凭据。"; die "无法拉取 $REPO_URL"; }
      else
        die "取代码失败：$REPO_URL（本机没有 git，快照下载也没成功，检查网络）"
      fi
    fi
    DEPLOY_ENV+=("REPO_URL=$REPO_URL")
  fi
  env "${DEPLOY_ENV[@]}" bash "$script" || die "部署失败，见上方日志"
}

action_install() {
  printf '\n%s安装 / 重新配置%s\n' "$B" "$N"
  dep_line
  load_env_defaults
  load_state_full

  if is_installed; then
    if [[ -r $ENV_FILE ]]; then
      warn "检测到已安装：$(env_get ROOT_DIR '?') · 端口 $(env_get PORT '?')"
    else
      warn "检测到残留的服务单元：$UNIT_FILE"
    fi
    confirm "继续：保留现有配置重新部署？（回车=是）" y || { echo "  已取消"; return 0; }
  fi

  # --- 1/4 代码来源 ---
  log "第 1 步 / 4：代码来源"
  if [[ -n $SCRIPT_DIR ]]; then
    SRC_DIR=$SCRIPT_DIR
    REPO_URL=${REPO_URL:-$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null || true)}
    if [[ -z ${REPO_URL:-} ]]; then
      REPO_URL=$DEFAULT_REPO_URL
      warn "本机目录没有 origin，更新源将指向 $REPO_URL"
    fi
    ok "使用本机目录 $SRC_DIR（更新源 $REPO_URL）"
  else
    SRC_DIR=''
    # 仓库地址和分支不再询问；取代码用快照下载，不需要 git：默认用 GH_OWNER/GH_REPO，需要换就提前设 REPO_URL / BRANCH
    REPO_URL=${REPO_URL:-${ST_REPO:-$DEFAULT_REPO_URL}}
    ok "代码来源 $REPO_URL"
  fi
  BRANCH=${BRANCH:-${ST_BRANCH:-main}}

  # --- 2/4 站点参数 ---
  log "第 2 步 / 4：站点参数"
  prompt ROOT_DIR "照片目录（绝对路径）" "${ROOT_DIR:-${DEF_ROOT:-/home/photos}}"
  if [[ ! -d $ROOT_DIR ]]; then
    confirm "$ROOT_DIR 不存在，创建它？" y || die "目录不存在"
    mkdir -p "$ROOT_DIR"
  fi
  ROOT_DIR=$(cd "$ROOT_DIR" && pwd -P)
  ok "照片目录 $ROOT_DIR"

  prompt SITE_TITLE "页面标题" "${SITE_TITLE:-${DEF_TITLE:-相册}}"
  prompt PORT "监听端口" "${PORT:-${DEF_PORT:-8787}}"
  [[ $PORT =~ ^[0-9]+$ ]] && (( PORT > 0 && PORT < 65536 )) || die "端口不合法：$PORT"

  if [[ -z ${MOUNT_MODE:-} ]]; then
    if (( NONINTERACTIVE )); then
      MOUNT_MODE=${ST_MOUNT:-1}
    else
      echo "  访问方式："
      echo "    1) 独立域名根目录，如 https://photos.example.com/"
      echo "    2) 已有站点的子路径，如 https://example.com/photos/"
      prompt MOUNT_MODE "选择 [1/2]" "${ST_MOUNT:-${DEF_BASE:+2}}"
      MOUNT_MODE=${MOUNT_MODE:-1}
    fi
  fi

  if [[ ${MOUNT_MODE} == 2 ]]; then
    prompt BASE_PATH "子路径前缀" "${BASE_PATH:-${DEF_BASE:-/photos}}"
    [[ ${BASE_PATH} == /* ]] || BASE_PATH="/$BASE_PATH"
    BASE_PATH=${BASE_PATH%/}
  else
    BASE_PATH=${BASE_PATH:-}
  fi

  local def_user
  def_user=$(stat -c %U "$ROOT_DIR" 2>/dev/null || echo root)
  prompt SERVICE_USER "运行服务的用户" "${SERVICE_USER:-${ST_USER:-$def_user}}"
  id "$SERVICE_USER" >/dev/null 2>&1 || die "用户不存在：$SERVICE_USER"

  # --- 3/4 安装 ---
  log "第 3 步 / 4：安装到 $APP_DIR"
  FORCE_ENV=1
  do_deploy

  # --- 4/4 反向代理 ---
  log "第 4 步 / 4：反向代理"
  CADDY_MODE=${CADDY_MODE:-}
  if [[ -z $CADDY_MODE ]]; then
    CADDY_MODE=none
    if (( ! NONINTERACTIVE )); then
      if command -v "$CADDY_BIN" >/dev/null 2>&1; then
        confirm "检测到 Caddy，现在配好反向代理？" y && CADDY_MODE=auto
      elif command -v nginx >/dev/null 2>&1; then
        confirm "检测到 nginx（不装 Caddy），打印 nginx 反代片段？" y && CADDY_MODE=nginx
      else
        confirm "没装反向代理软件，要我装 Caddy 并配好吗？（默认不装）" n && CADDY_MODE=auto
      fi
    fi
  fi

  DOMAIN=${DOMAIN:-$ST_DOMAIN}
  if [[ ${CADDY_MODE} == nginx ]]; then
    if [[ -z ${DOMAIN:-} ]] && (( ! NONINTERACTIVE )); then
      prompt DOMAIN "域名（需已解析到本机）" ""
    fi
    if [[ -z ${DOMAIN:-} ]]; then
      warn "没有域名，跳过。手动写法：proxy_pass http://127.0.0.1:$PORT"
      CADDY_MODE=none
    else
      print_nginx_snippet "$DOMAIN" "$PORT" "$BASE_PATH"
    fi
  elif [[ ${CADDY_MODE} != none ]]; then
    if ensure_caddy; then
      if [[ -z ${DOMAIN:-} ]] && (( ! NONINTERACTIVE )); then
        prompt DOMAIN "域名（需已解析到本机）" ""
      fi
      if [[ -z ${DOMAIN:-} ]]; then
        warn "没有域名，跳过 Caddy 配置。手动反代写法：reverse_proxy 127.0.0.1:$PORT"
        CADDY_MODE=none
      elif [[ ${MOUNT_MODE} == 2 ]]; then
        print_caddy_subpath "$DOMAIN" "$PORT"
        CADDY_MODE=subpath
      else
        if apply_caddy_subdomain "$DOMAIN" "$PORT"; then CADDY_MODE=subdomain; else CADDY_MODE=none; fi
      fi
    else
      if [[ -n ${DOMAIN:-} ]]; then
        warn "没有配置反代。手动写法：在 $CADDYFILE 里加"
        echo "      $DOMAIN {"
        echo "          reverse_proxy 127.0.0.1:$PORT"
        echo "      }"
      else
        warn "反代没配。稍后可在菜单 6 里配（不装 Caddy 也能拿到片段）"
      fi
      CADDY_MODE=none
    fi
  fi

  # --- 命令行入口 ---
  install_cli || true

  # --- 记安装信息 ---
  ST_USER=$SERVICE_USER; ST_REPO=${REPO_URL:-$ST_REPO}; ST_BRANCH=$BRANCH
  ST_DOMAIN=${DOMAIN:-}; ST_MOUNT=$MOUNT_MODE; ST_CADDY=$CADDY_MODE
  save_state

  # --- 总结 ---
  echo
  ok "安装完成"
  printf '    照片目录   %s\n' "$ROOT_DIR"
  printf '    本地地址   http://127.0.0.1:%s%s/\n' "$PORT" "$BASE_PATH"
  if [[ ${CADDY_MODE} == subdomain ]]; then
    printf '    公网地址   https://%s/\n' "$DOMAIN"
  elif [[ ${CADDY_MODE} == nginx ]]; then
    printf '    反代       nginx 片段已打印（%s）\n' "/root/photo-directory-nginx-snippet.txt"
  fi
  printf '    运行配置   %s\n' "$ENV_FILE"
  printf '    服务单元   %s\n' "$UNIT_FILE"
  printf '    管理入口   %s（任意目录输入 %s 进菜单）\n' "$CMD_NAME" "$CMD_NAME"
  echo
  echo "  下一步：输入 $CMD_NAME 进菜单，可更新、改配置、诊断。"
  if [[ -n ${DOMAIN:-} ]]; then
    echo "  提醒：$DOMAIN 需解析到本机且 80/443 能直达，Caddy 才能签发证书。"
  fi
}

# -------------------------------------------------------------- 2) 更新 ----
action_update() {
  printf '\n%s更新代码%s\n' "$B" "$N"
  is_installed || { warn "还没安装，先跑 1) 安装"; return 1; }
  load_state_full

  local old='' new=''
  if [[ -d $APP_DIR/.git ]]; then
    old=$(git -C "$APP_DIR" log -1 --pretty='%h %s' 2>/dev/null || true)
    [[ -n $old ]] && printf '    当前版本   %s\n' "$old"
  else
    warn "$APP_DIR 不是 git 仓库（当前安装来自 zip / 本地目录）"
    echo "      → 请用 1) 安装，选择同样的仓库地址重新部署，配置会保留。"
    return 1
  fi

  log "拉取并重启（配置 $ENV_FILE 不会被覆盖）"
  ROOT_DIR=$(env_get ROOT_DIR "$APP_DIR"); PORT=$(env_get PORT 8787)
  SITE_TITLE=$(env_get SITE_TITLE '相册'); BASE_PATH=$(env_get BASE_PATH '')
  SERVICE_USER=${ST_USER:-$(stat -c %U "$ROOT_DIR" 2>/dev/null || echo root)}
  FORCE_ENV=0
  SRC_DIR=''
  if ! env "APP_DIR=$APP_DIR" "ENV_FILE=$ENV_FILE" "UNIT_DIR=$UNIT_DIR" "SYSTEMCTL=$SYSTEMCTL" \
      "ROOT_DIR=$ROOT_DIR" "PORT=$PORT" "SITE_TITLE=$SITE_TITLE" "BASE_PATH=$BASE_PATH" \
      "SERVICE_USER=$SERVICE_USER" "FORCE_ENV=0" "QUIET_SUMMARY=1" \
      bash "$APP_DIR/deploy.sh"; then
    warn "更新失败"
    return 1
  fi

  install_cli >/dev/null 2>&1 || true
  if [[ -d $APP_DIR/.git ]]; then
    new=$(git -C "$APP_DIR" log -1 --pretty='%h %s' 2>/dev/null || true)
    if [[ -n $new && $new != "$old" ]]; then
      ok "已更新到 $new"
    else
      ok "已是最新（$new）"
    fi
  else
    ok "已按快照更新（未使用 git）"
  fi
}

# -------------------------------------------------------------- 3) 状态 ----
action_status() {
  printf '\n%s运行状态%s\n' "$B" "$N"
  if ! is_installed; then
    warn "未安装（找不到 $UNIT_FILE）"
    return 1
  fi
  local port base root title
  port=$(env_get PORT 8787); base=$(env_get BASE_PATH '')
  root=$(env_get ROOT_DIR '?'); title=$(env_get SITE_TITLE '?')

  printf '    照片目录   %s\n' "$root"
  printf '    页面标题   %s\n' "$title"
  printf '    监听       %s\n' "$(env_get HOST 127.0.0.1):$port"
  printf '    子路径     %s\n' "${base:-（根目录）}"
  printf '    配置       %s\n' "$ENV_FILE"
  printf '    代码       %s\n' "$APP_DIR"
  if [[ -d $APP_DIR/.git ]]; then
    printf '    版本       %s\n' "$(git -C "$APP_DIR" log -1 --pretty='%h %s' 2>/dev/null || echo '?')"
  fi
  hr

  if service_active; then
    local since
    since=$(systemctl show -p ActiveEnterTimestamp --value "$SERVICE_NAME" 2>/dev/null || true)
    if [[ -n $since ]]; then ok "服务运行中（启动于 $since）"; else ok "服务运行中"; fi
  else
    warn "服务未运行"
    $SYSTEMCTL status "$SERVICE_NAME" --no-pager -l 2>/dev/null | head -20 | sed 's/^/      /' || true
  fi

  if ss -ltn 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"; then
    ok "端口 $port 正在监听"
  else
    warn "端口 $port 没有监听"
  fi

  self_check || true

  if caddy_block_exists; then
    ok "Caddy 站点块存在（$CADDYFILE）"
  else
    printf '    %sCaddy 未配置本工具的站点块%s\n' "$D" "$N"
  fi
}

# -------------------------------------------------------------- 4) 日志 ----
action_logs() {
  printf '\n%s最近日志（%s）%s\n' "$B" "$SERVICE_NAME" "$N"
  journalctl -u "$SERVICE_NAME" -n 80 --no-pager 2>/dev/null | sed 's/^/  /' \
    || warn "没有日志（服务可能从未启动）"
  echo
  echo "  实时跟随： journalctl -u $SERVICE_NAME -f"
  echo "  仅错误：   journalctl -u $SERVICE_NAME -p err -n 50 --no-pager"
}

# -------------------------------------------------------------- 5) 改配置 ----
action_config() {
  printf '\n%s修改配置%s\n' "$B" "$N"
  is_installed || { warn "还没安装，先跑 1) 安装"; return 1; }
  load_env_defaults; load_state_full

  local root port title base user host
  root=$(env_get ROOT_DIR /home/photos); port=$(env_get PORT 8787)
  host=${HOST:-$(env_get HOST 127.0.0.1)}
  title=$(env_get SITE_TITLE '相册'); base=$(env_get BASE_PATH '')

  echo "  直接回车表示保持不变"
  prompt root "照片目录" "$root"
  [[ -d $root ]] || { confirm "$root 不存在，创建？" y && mkdir -p "$root" || die "目录不存在"; }
  root=$(cd "$root" && pwd -P)
  prompt title "页面标题" "$title"
  prompt port "监听端口" "$port"
  [[ $port =~ ^[0-9]+$ ]] && (( port > 0 && port < 65536 )) || die "端口不合法：$port"
  echo "  监听地址：127.0.0.1 只给本机 / 反代用；0.0.0.0 允许 http://IP:端口 直连"
  prompt host "监听地址" "$host"
  prompt base "子路径（留空=根目录）" "$base"
  [[ -n $base ]] && { [[ $base == /* ]] || base="/$base"; base=${base%/}; }

  user=${ST_USER:-$(stat -c %U "$root" 2>/dev/null || echo root)}
  prompt user "运行用户" "$user"
  id "$user" >/dev/null 2>&1 || die "用户不存在：$user"

  log "写入 $ENV_FILE"
  cat > "$ENV_FILE" <<EOF
# photo-directory 运行配置，改完执行：sudo systemctl restart photo-directory
ROOT_DIR=$root
HOST=$host
PORT=$port
SITE_TITLE=$title
# 挂在子路径（如 example.com/photos/）时写 /photos，独立子域名留空
BASE_PATH=$base
# 目录页缓存；想发完照片立刻可见就改成 no-store
LIST_CACHE_CONTROL="public, max-age=30"
EOF
  chmod 644 "$ENV_FILE"

  # 单元里的 User / 环境可能变了，重新生成更稳
  restart_service
  self_check || true

  ST_USER=$user
  [[ -n $base ]] && ST_MOUNT=2 || ST_MOUNT=1
  save_state

  # 端口变了，Caddy 里的反代目标要跟着改
  if [[ ${ST_CADDY:-none} == subdomain && -n ${ST_DOMAIN:-} ]] && caddy_block_exists; then
    log "同步 Caddy 反代端口 → $port"
    apply_caddy_subdomain "$ST_DOMAIN" "$port" || true
  fi

  ok "配置已生效"
}

# -------------------------------------------------------------- 6) 反代 ----
action_caddy() {
  printf '\n%s反向代理（Caddy）%s\n' "$B" "$N"
  load_state_full
  local port domain
  port=$(env_get PORT 8787)

  echo "  1) 子域名反代：把站点块追加到 $CADDYFILE（推荐）"
  echo "  2) 子路径片段：打印 handle 片段，手动粘贴到已有站点块"
  echo "  3) 移除本工具写入的站点块"
  echo "  4) 校验并重载 Caddy"
  echo "  5) 打印 nginx 反代片段（不装 Caddy）"
  echo "  0) 返回"
  local sel; prompt sel "选择" "1"
  case $sel in
    1)
      prompt domain "域名（需已解析到本机）" "${ST_DOMAIN:-}"
      [[ -n $domain ]] || { warn "域名不能为空"; return 1; }
      ensure_caddy || return 1
      if apply_caddy_subdomain "$domain" "$port"; then
        ST_DOMAIN=$domain; ST_CADDY=subdomain
        [[ -n "$(env_get BASE_PATH '')" ]] && ST_MOUNT=2 || ST_MOUNT=1
        save_state
      fi
      ;;
    2)
      prompt domain "域名" "${ST_DOMAIN:-}"
      [[ -n $domain ]] || { warn "域名不能为空"; return 1; }
      print_caddy_subpath "$domain" "$port"
      ST_DOMAIN=$domain; ST_CADDY=subpath; ST_MOUNT=2; save_state
      ;;
    3)
      caddy_block_exists || { warn "$CADDYFILE 里没有本工具的站点块"; return 0; }
      remove_caddy_block || return 1
      ST_CADDY=none; save_state
      ;;
    4)
      command -v "$CADDY_BIN" >/dev/null 2>&1 || { warn "没有安装 Caddy"; return 1; }
      if "$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile; then
        $SYSTEMCTL reload "$CADDY_SERVICE" && ok "已重载"
      else
        warn "配置不合法，未重载"
      fi
      ;;
    5)
      prompt domain "域名" "${ST_DOMAIN:-}"
      [[ -n $domain ]] || { warn "域名不能为空"; return 1; }
      print_nginx_snippet "$domain" "$port" "$(env_get BASE_PATH '')"
      ST_DOMAIN=$domain; ST_CADDY=nginx; save_state
      ;;
    0) return 0 ;;
    *) warn "无效选项" ;;
  esac
}

# -------------------------------------------------------------- 7) 诊断 ----
action_diagnose() {
  printf '\n%s公网访问诊断%s\n' "$B" "$N"
  local port domain code
  port=$(env_get PORT 8787)
  load_state_full; domain=${ST_DOMAIN:-}

  echo "  [1] 本机服务"
  if service_active; then ok "photo-directory 运行中"; else warn "photo-directory 未运行"; fi
  if ss -ltn 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"; then
    ok "端口 $port 已监听"
  else
    warn "端口 $port 未监听"
  fi
  if [[ "$(env_get HOST 127.0.0.1)" == "127.0.0.1" ]]; then
    printf '    %s只绑本机回环，外部无法用 http://IP:%s 直连（要直连：菜单 5 把监听地址改成 0.0.0.0）%s
' "$D" "$port" "$N"
  fi
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://127.0.0.1:${port}$(env_get BASE_PATH '')/" 2>/dev/null || true)
  code=${code:-000}
  [[ $code == 200 ]] && ok "本机 HTTP 200" || warn "本机 HTTP $code"

  echo
  echo "  [2] 80 / 443 被谁占用"
  if command -v ss >/dev/null 2>&1; then
    local hit
    hit=$(ss -ltnp 2>/dev/null | grep -E ':(80|443)[[:space:]]' || true)
    if [[ -n $hit ]]; then
      printf '%s\n' "$hit" | sed 's/^/      /'
      if printf '%s' "$hit" | grep -q '"caddy"'; then
        ok "Caddy 占着 80/443"
      else
        warn "80/443 不是 Caddy 在听 —— 公网请求会被别的服务接走（典型是宿主机 nginx / 面板网关）"
      fi
    else
      warn "80/443 没有监听"
    fi
  fi

  echo
  echo "  [3] Caddy 证书状态"
  if [[ -n $domain ]]; then
    local errs
    errs=$(journalctl -u "$CADDY_SERVICE" -n 200 --no-pager 2>/dev/null | grep -c 'acme_client.*challenge failed' || true)
    if [[ ${errs:-0} -gt 0 ]]; then
      warn "最近 200 行日志里有 $errs 条 ACME 失败"
      journalctl -u "$CADDY_SERVICE" -n 200 --no-pager 2>/dev/null \
        | grep 'challenge failed' | tail -2 | sed 's/.*"detail":"/      detail: /; s/".*//'
      echo "      → 多半是公网 80/443 没到本机：域名解析到宿主，请求被宿主机代理截走了。"
      echo "      → 处理方式：宿主 nginx 反代到 本机:${port}，或把宿主 80/443 端口映射进容器。"
    else
      ok "没有 ACME 失败记录"
    fi
  else
    printf '    %s未配置域名，跳过%s\n' "$D" "$N"
  fi

  echo
  echo "  [4] 公网访问"
  if [[ -n $domain ]]; then
    local h c
    h=$(curl -sI -m 8 -o /dev/null -w '%{http_code}' "http://$domain/" 2>/dev/null || true)
    c=$(curl -skI -m 8 -o /dev/null -w '%{http_code}' "https://$domain/" 2>/dev/null || true)
    h=${h:-000}; c=${c:-000}
    printf '    http://%s  → %s\n' "$domain" "$h"
    printf '    https://%s → %s\n' "$domain" "$c"
    echo "      （从本机发起；若本机在墙内可能不准，可用外部机器再试一次）"
  else
    printf '    %s未配置域名，跳过%s\n' "$D" "$N"
  fi
}

# -------------------------------------------------------------- 8) 卸载 ----
action_uninstall() {
  printf '\n%s卸载%s\n' "$B" "$N"
  is_installed || { warn "未安装"; return 0; }
  warn "将停止并删除 photo-directory 服务"
  confirm "确定卸载？" n || { echo "  已取消"; return 0; }

  $SYSTEMCTL disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
  rm -f "$UNIT_FILE"
  $SYSTEMCTL daemon-reload || true

  if confirm "删除配置 $ENV_FILE ？" y; then rm -f "$ENV_FILE"; fi
  if confirm "删除代码目录 $APP_DIR ？" n; then rm -rf "$APP_DIR"; fi
  ok "服务已移除"

  if caddy_block_exists; then
    if confirm "同时移除 Caddy 里的站点块？" y; then remove_caddy_block || true; fi
  fi
  remove_cli || true
  rm -f "$STATE_FILE"
  ok "卸载完成"
}

# ------------------------------------------------------------------- 菜单 ----
render_menu() {
  local state_line='未安装'
  if is_installed; then
    local port title
    port=$(env_get PORT 8787); title=$(env_get SITE_TITLE '')
    state_line="已安装 · $(env_get ROOT_DIR '?') · :$port · $title"
  fi
  printf '\n%s╭──────────────────────────────────────────────────────────╮%s\n' "$B" "$N"
  printf '%s│%s  photo-directory 管理面板                              %s│%s\n' "$B" "$N" "$B" "$N"
  printf '%s╰──────────────────────────────────────────────────────────╯%s\n' "$B" "$N"
  printf '  %s%s%s\n' "$D" "$state_line" "$N"
  if service_active; then printf '  %s服务状态：运行中%s\n' "$G" "$N"
  elif is_installed; then printf '  %s服务状态：未运行%s\n' "$Y" "$N"
  fi
  echo
  echo "   1) 安装 / 重新配置      2) 更新代码"
  echo "   3) 运行状态             4) 查看日志"
  echo "   5) 修改配置             6) 反向代理（Caddy）"
  echo "   7) 公网访问诊断         8) 卸载"
  echo "   0) 退出"
  echo
}

menu_loop() {
  while true; do
    render_menu
    printf '  请选择 [0-8]: '
    local sel; sel=$(_read)
    case $sel in
      1) action_install ;;
      2) action_update ;;
      3) action_status ;;
      4) action_logs ;;
      5) action_config ;;
      6) action_caddy ;;
      7) action_diagnose ;;
      8) action_uninstall ;;
      0|q|Q|'') echo "  再见"; exit 0 ;;
      *) warn "无效选项：$sel" ;;
    esac
    pause
  done
}

# ------------------------------------------------------------------- 入口 ----
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --install)   ACTION=install ;;
  --update)    ACTION=update ;;
  --status)    ACTION=status ;;
  --logs)      ACTION=logs ;;
  --config)    ACTION=config ;;
  --caddy)     ACTION=caddy ;;
  --diagnose)  ACTION=diagnose ;;
  --uninstall) ACTION=uninstall ;;
  '')          ACTION=menu ;;
  *) usage; die "未知参数：$1" ;;
esac

if [[ $EUID -ne 0 ]]; then die "需要 root：curl -fsSL ... | sudo bash"; fi
detect_os

case $ACTION in
  install)   action_install ;;
  update)    action_update ;;
  status)    action_status ;;
  logs)      action_logs ;;
  config)    action_config ;;
  caddy)     action_caddy ;;
  diagnose)  action_diagnose ;;
  uninstall) action_uninstall ;;
  menu)
    if (( ! HAVE_TTY )) && (( ! NONINTERACTIVE )); then
      printf '未检测到交互终端。可用参数直接执行：\n'
      usage
      exit 1
    fi
    menu_loop
    ;;
esac
