#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# photo-directory 部署脚本（非交互，适合 VPS 手动更新或 CI）
#
#   首次：sudo REPO_URL=git@github.com:you/photo-directory.git bash deploy.sh
#   用本机目录装：sudo SRC_DIR=/tmp/photo-directory bash deploy.sh
#   以后：sudo bash /opt/photo-directory/deploy.sh
#
# 做四件事：取代码 → 写配置 → 生成 systemd 单元 → 重启并自检
#
# 可覆盖的环境变量：
#   APP_DIR REPO_URL BRANCH SRC_DIR ROOT_DIR PORT BASE_PATH SITE_TITLE
#   SERVICE_USER ENV_FILE UNIT_DIR SYSTEMCTL SKIP_GIT FORCE_ENV
# ---------------------------------------------------------------------------
set -Eeuo pipefail

# 私有仓库缺凭据时，git 会卡在 "Username for 'https://github.com':"
# 直接失败并给出提示，比挂在交互提示上好排查
export GIT_TERMINAL_PROMPT=0

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")
APP_DIR=${APP_DIR:-/opt/photo-directory}
REPO_URL=${REPO_URL:-}
BRANCH=${BRANCH:-main}
SRC_DIR=${SRC_DIR:-}
ENV_FILE=${ENV_FILE:-/etc/photo-directory.env}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
SYSTEMCTL=${SYSTEMCTL:-systemctl}
SKIP_GIT=${SKIP_GIT:-0}
FORCE_ENV=${FORCE_ENV:-0}

log() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

# root 与普通用户可能操作同一仓库，显式放行，避免 .git 属主不一致
# 触发 "detected dubious ownership" 让 git pull 直接失败
mark_safe_dir() {
  command -v git >/dev/null 2>&1 || return 0
  git config --global --add safe.directory "$APP_DIR" >/dev/null 2>&1 || true
}

# git 失败时给一句人话，别让人对着 "could not read Username" 发呆
git_or_die() {
  if ! "$@"; then
    cat >&2 <<'TIP'
拉取失败：
  · 私有仓库 → 用 SSH 地址（git@github.com:xiviewer/photo-directory.git），或给 root 配好 PAT / deploy key
  · 公开仓库 → 检查仓库名、分支、以及 VPS 能否访问 github.com
  · 想改用本机目录安装 → sudo SRC_DIR=/path/to/photo-directory bash install.sh --install
TIP
    exit 1
  fi
}

# ------------------------------------------------------- 快照下载（无 git） ----
have_git() { command -v git >/dev/null 2>&1; }

tarball_url() { # 仓库地址 分支 → codeload 快照地址
  local u=$1 b=$2 path
  case $u in
    *github.com[:/]*)
      path=${u#*github.com}; path=${path#:}; path=${path#/}; path=${path%.git}
      printf 'https://codeload.github.com/%s/tar.gz/refs/heads/%s' "$path" "$b" ;;
    *) return 1 ;;
  esac
}

fetch_snapshot() { # 目标目录：下载并解包仓库快照，不需要 git
  local dest=$1 url tgz
  url=$(tarball_url "$REPO_URL" "$BRANCH") || return 1
  tgz=$(mktemp)
  log "下载快照：$url"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 180 "$url" -o "$tgz" || { rm -f "$tgz"; return 1; }
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$tgz" "$url" || { rm -f "$tgz"; return 1; }
  else
    rm -f "$tgz"; return 1
  fi
  mkdir -p "$dest"
  tar -xzf "$tgz" -C "$dest" --strip-components=1 || { rm -f "$tgz"; return 1; }
  rm -f "$tgz"
}

sync_tree() { # 源目录 目标目录：覆盖式同步，不动 .git / node_modules
  mkdir -p "$2"
  tar -C "$1" --exclude=.git --exclude=node_modules -cf - . | tar -C "$2" -xf -
}

# ------------------------------------------------------------------ 取代码 ----
if [[ "$SKIP_GIT" == "1" ]]; then
  log "跳过 git（SKIP_GIT=1），直接使用 $APP_DIR 里的文件"
  [[ -f "$APP_DIR/server.mjs" ]] || die "缺少 $APP_DIR/server.mjs"
elif [[ -d "$APP_DIR/.git" ]]; then
  log "拉取更新：$APP_DIR（$BRANCH）"
  mark_safe_dir
  git_or_die git -C "$APP_DIR" fetch --prune origin "$BRANCH"
  git_or_die git -C "$APP_DIR" checkout -q "$BRANCH"
  git_or_die git -C "$APP_DIR" pull --ff-only origin "$BRANCH"
  log "当前版本：$(git -C "$APP_DIR" log -1 --pretty='%h %s')"
elif [[ -n "$SRC_DIR" ]]; then
  origin_url=""
  if [[ -d "$SRC_DIR/.git" ]]; then
    origin_url=$(git -C "$SRC_DIR" remote get-url origin 2>/dev/null || true)
  fi
  if [[ -d "$SRC_DIR/.git" && ! -e "$APP_DIR" ]] && have_git; then
    log "从本地仓库克隆：$SRC_DIR → $APP_DIR"
    git clone --depth 1 --branch "$BRANCH" "file://$SRC_DIR" "$APP_DIR"
    if [[ -n "$origin_url" ]]; then
      git -C "$APP_DIR" remote set-url origin "$origin_url"
      log "origin 已指向 $origin_url"
    fi
  else
    log "复制文件：$SRC_DIR → $APP_DIR"
    mkdir -p "$APP_DIR"
    tar -C "$SRC_DIR" --exclude=.git --exclude=node_modules -cf - . | tar -C "$APP_DIR" -xf -
  fi
  mark_safe_dir
elif [[ -n "$REPO_URL" ]]; then
  log "取代码（快照下载，不需要 git）：$REPO_URL（$BRANCH）"
  SNAP=$(mktemp -d)
  if fetch_snapshot "$SNAP"; then
    sync_tree "$SNAP" "$APP_DIR"
    log "已同步到 $APP_DIR"
  elif have_git && [[ ! -f "$APP_DIR/server.mjs" ]]; then
    log "快照失败，改用 git 克隆"
    mkdir -p "$(dirname "$APP_DIR")"
    git_or_die git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$APP_DIR"
    mark_safe_dir
  else
    die "取代码失败：$REPO_URL（检查网络连通性和仓库名 / 分支）"
  fi
  rm -rf "$SNAP"
elif [[ -n "$SCRIPT_DIR" && -d "$SCRIPT_DIR/.git" ]]; then
  REPO_URL=$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null || true)
  log "未指定来源，使用脚本所在仓库 $SCRIPT_DIR"
  git clone --depth 1 --branch "$BRANCH" "file://$SCRIPT_DIR" "$APP_DIR"
  if [[ -n "$REPO_URL" ]]; then git -C "$APP_DIR" remote set-url origin "$REPO_URL"; fi
  mark_safe_dir
else
  die "首次部署需要 REPO_URL 或 SRC_DIR，例如：
  sudo REPO_URL=git@github.com:you/photo-directory.git bash deploy.sh
  sudo SRC_DIR=/tmp/photo-directory bash deploy.sh"
fi

# -------------------------------------------------------------------- 配置 ----
ROOT_DIR=${ROOT_DIR:-/home/photos}
DIR_OWNER=$(stat -c %U "$ROOT_DIR" 2>/dev/null || echo root)
SERVICE_USER=${SERVICE_USER:-$DIR_OWNER}
id "$SERVICE_USER" >/dev/null 2>&1 || die "用户不存在：$SERVICE_USER"

if [[ ! -f "$ENV_FILE" || "$FORCE_ENV" == "1" ]]; then
  log "写入配置 $ENV_FILE"
  mkdir -p "$(dirname "$ENV_FILE")"
  cat > "$ENV_FILE" <<EOF
# photo-directory 运行配置，改完执行：sudo systemctl restart photo-directory
ROOT_DIR=$ROOT_DIR
HOST=127.0.0.1
PORT=${PORT:-8787}
SITE_TITLE=${SITE_TITLE:-相册}
# 挂在子路径（如 example.com/photos/）时写 /photos，独立子域名留空
BASE_PATH=${BASE_PATH:-}
# 目录页缓存；想发完照片立刻可见就改成 no-store
LIST_CACHE_CONTROL="public, max-age=30"
EOF
  chmod 644 "$ENV_FILE"
else
  log "沿用已有配置 $ENV_FILE（FORCE_ENV=1 可强制重写）"
fi

# ---------------------------------------------------------------- systemd ----
NODE_BIN=$(command -v node || true)
[[ -n "$NODE_BIN" && -x "$NODE_BIN" ]] || die "找不到 node（PATH=$PATH），先装 Node.js 18+，或指定 NODE_BIN"

log "生成单元 $UNIT_DIR/photo-directory.service（User=$SERVICE_USER）"
mkdir -p "$UNIT_DIR"
cat > "$UNIT_DIR/photo-directory.service" <<EOF
[Unit]
Description=photo-directory - browse $ROOT_DIR over HTTP
After=network.target

[Service]
Type=simple
User=$SERVICE_USER
Group=$(id -gn "$SERVICE_USER" 2>/dev/null || echo "$SERVICE_USER")
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$NODE_BIN $APP_DIR/server.mjs
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only

[Install]
WantedBy=multi-user.target
EOF

$SYSTEMCTL daemon-reload
$SYSTEMCTL enable photo-directory.service >/dev/null 2>&1 || true
$SYSTEMCTL restart photo-directory.service
sleep 1

# -------------------------------------------------------------------- 自检 ----
PORT_NOW=$(awk -F= '/^PORT=/{print $2}' "$ENV_FILE" | tr -d ' "')
BASE_NOW=$(awk -F= '/^BASE_PATH=/{print $2}' "$ENV_FILE" | tr -d ' "')
URL="http://127.0.0.1:${PORT_NOW:-8787}${BASE_NOW}/"
ok=0
for _ in 1 2 3 4 5; do
  if curl -fsS -o /dev/null -m 5 "$URL"; then ok=1; break; fi
  sleep 1
done
if [[ "$ok" == "1" ]]; then
  log "服务正常：$URL"
else
  echo "自检失败，看日志：journalctl -u photo-directory -n 50 --no-pager" >&2
  exit 1
fi

if [[ ${QUIET_SUMMARY:-0} != 1 ]]; then
  cat <<EOF

常用命令：
  journalctl -u photo-directory -f
  sudo systemctl restart photo-directory
  sudo bash $APP_DIR/deploy.sh          # 拉取更新
EOF
fi
