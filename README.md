# photo-directory

把 VPS 上 `/home/photos` 这样的本地目录，做成和 `r2-directory` **一模一样的目录浏览页**：面包屑、按名称 / 大小 / 时间排序、当前页筛选、分页、深色模式、文件直读（Range 断点续传、ETag/304、CORS）、`?json=1` 与 `/__api/list` JSON 接口。

零依赖单进程，一条命令装好，以后 `git pull` 更新。页面样式与交互沿用原项目（MIT），只把数据源从 R2 换成磁盘。

## 一键安装

```bash
curl -fsSL https://raw.githubusercontent.com/xiviewer/photo-directory/main/install.sh | sudo bash
```

运行后进的是**管理面板**，装完不用记命令，随时 `sudo bash install.sh` 回来操作：

```
   1) 安装 / 重新配置      2) 更新代码
   3) 运行状态             4) 查看日志
   5) 修改配置             6) 反向代理（Caddy）
   7) 公网访问诊断         8) 卸载
   0) 退出
```

也可以在仓库目录里直接 `sudo bash install.sh`。

仓库地址和分支不再询问，默认就用 `https://github.com/xiviewer/photo-directory.git`（`main`）。要换仓库：`sudo REPO_URL=... BRANCH=... bash install.sh --install`。

安装时会依次问（每项都有默认值，直接回车即可）：

| 问题 | 默认 | 说明 |
| --- | --- | --- |
| 分支 | `main` | 回车即 `main` |
| 照片目录 | `/home/photos` | 不存在会问你要不要创建 |
| 页面标题 | `相册` | 显示在页面左上角和标签页 |
| 监听端口 | `8787` | 只绑 `127.0.0.1`，公网走 Caddy |
| 访问方式 | `1` | 1 = 独立域名根目录，2 = 已有站点子路径 |
| 运行用户 | 照片目录的属主 | 默认就能读到文件，避开权限坑 |
| 配 Caddy？ | `y` | 自动装 Caddy（Debian/Ubuntu）、写站点块、校验、重载，失败自动回滚 |

脚本自己完成：装 Node 18+（缺就用 NodeSource 装 20）、装 Caddy、写 `/etc/photo-directory.env`、生成 systemd 单元、启动并 curl 自检。安装参数会记到 `/etc/photo-directory.state`，更新和改配置都从这里取，不会再问一遍。

## 菜单里各选项做什么

| 选项 | 动作 |
| --- | --- |
| 1 安装 / 重新配置 | 首装；已装过会用现有值做默认，重跑不会丢配置 |
| 2 更新代码 | `git pull` → 重生成单元 → 重启 → 自检，`/etc/photo-directory.env` 不动 |
| 3 运行状态 | 目录 / 端口 / 版本 / 服务状态 / 端口监听 / 本机 HTTP 自检 / Caddy 站点块 |
| 4 查看日志 | 最近 80 行，附实时跟随和只看错误的命令 |
| 5 修改配置 | 改目录 / 标题 / 端口 / 子路径 / 运行用户，写盘后重启自检，端口变了同步改 Caddy |
| 6 反向代理 | 追加 / 更新站点块、打印子路径片段、移除本工具的块、校验并重载 |
| 7 公网访问诊断 | 本机服务、80/443 被谁占用、ACME 证书失败原因、域名 http/https 可达性 |
| 8 卸载 | 停服务删单元，可分别选删配置 / 代码 / Caddy 站点块 |

## 不进菜单，用参数

```bash
sudo bash install.sh --install     # 安装或重新配置
sudo bash install.sh --update      # 拉取最新代码并重启
sudo bash install.sh --status      # 状态
sudo bash install.sh --logs        # 日志
sudo bash install.sh --config      # 改配置
sudo bash install.sh --caddy       # 反代
sudo bash install.sh --diagnose    # 公网 / 证书诊断
sudo bash install.sh --uninstall   # 卸载
```

## 不想问答：全自动

```bash
sudo NONINTERACTIVE=1 \
  REPO_URL=git@github.com:xiviewer/photo-directory.git \
  ROOT_DIR=/home/photos PORT=8787 MOUNT_MODE=1 SITE_TITLE=相册 \
  CADDY_MODE=subdomain DOMAIN=photos.example.com \
  bash install.sh --install
```

- `MOUNT_MODE`：`1` 根目录 / `2` 子路径（配 `BASE_PATH=/photos`）
- `CADDY_MODE`：`none` / `subdomain` / `subpath`

## 更新与卸载

```bash
sudo bash install.sh              # 菜单里选 2 / 8
sudo bash install.sh --update     # 等价于 git pull + 重启 + 自检
sudo bash install.sh --uninstall  # 卸载
```

更新走的是 `deploy.sh`：取代码 → 写配置（已存在就跳过）→ 生成单元 → 重启 → 自检。想强制重写配置用 `FORCE_ENV=1`。

## 为什么不直接用原来的 Worker

原项目的目录列表来自 R2 的 `Bucket.list()`，文件来自 `Bucket.get()`，这些 API 只在 Cloudflare Worker 环境里存在。所以做法是：

- **页面、URL 规则、JSON 结构**：照搬原项目；
- **数据源**：换成 `fs.readdir` + `fs.stat` + `fs.createReadStream`；
- R2 的 cursor 翻页换成本地能算总数的 `?page=N`（每页 500），并加了路径穿越 / 软链接越界防护。

| 原配置 | 现在 | 说明 |
| --- | --- | --- |
| `SITE_TITLE` | `SITE_TITLE` | 页面标题 |
| `FILE_CACHE_CONTROL` | `FILE_CACHE_CONTROL` | 默认 `public, max-age=604800` |
| `LIST_CACHE_CONTROL` | `LIST_CACHE_CONTROL` | 默认 `public, max-age=30` |
| `ENABLE_JSON` | `ENABLE_JSON` | `false` 关闭 JSON |
| `bucket_name` | `ROOT_DIR` | 照片根目录 |
| — | `HOST` / `PORT` | 默认 `127.0.0.1:8787` |
| — | `BASE_PATH` | 挂子路径时填 `/photos` |
| — | `HIDE_DOTFILES` | 默认 `true`，`.` 开头的文件不展示也不可直连 |
| — | `FOLLOW_SYMLINKS` | 默认 `true`，跟随后仍校验是否越出 `ROOT_DIR` |

## 文件结构

```
photo-directory/
├── install.sh                   # 管理面板：安装 / 更新 / 配置 / 反代 / 诊断 / 卸载
├── deploy.sh                    # 非交互部署 / 更新（install.sh 内部会调它）
├── server.mjs                   # HTTP 服务：路由、列目录、文件分发、Range/缓存、JSON
├── render.mjs                   # 目录页 / 错误页模板
├── mime.mjs                     # 扩展名 → Content-Type
├── package.json
├── Caddyfile.sample             # 手写 Caddy 配置时的参考
├── .github/workflows/deploy.yml # 可选：push 后自动让 VPS 拉取重启
├── .gitignore
├── LICENSE
└── README.md
```

## 安装后长这样

- 配置：`/etc/photo-directory.env`（改完 `sudo systemctl restart photo-directory`，或走菜单 5）
- 安装记录：`/etc/photo-directory.state`（菜单读写，用于更新和改配置）
- 单元：`/etc/systemd/system/photo-directory.service`
- 代码：`/opt/photo-directory`
- 日志：`journalctl -u photo-directory -f`

```ini
ROOT_DIR=/home/photos
HOST=127.0.0.1
PORT=8787
SITE_TITLE=相册
BASE_PATH=
LIST_CACHE_CONTROL="public, max-age=30"
AUTHOR=xiviewer
AUTHOR_URL=https://github.com/xiviewer
```

页脚显示「由 **xiviewer** 提供 · 相册」，作者名是链接，点了跳 GitHub 主页。要换成别的名字改 `AUTHOR` / `AUTHOR_URL`，然后 `sudo systemctl restart photo-directory`（或在菜单里选 5）。

## Caddy 两种接法

向导默认帮你配好第一种；想手动改也可以参考 `Caddyfile.sample`。

**A. 独立子域名**

```caddyfile
photos.example.com {
	encode zstd gzip
	reverse_proxy 127.0.0.1:8787
}
```

**B. 已有站点子路径**

```caddyfile
example.com {
	encode zstd gzip

	handle /photos* {          # 注意是 /photos*，不是 handle_path
		reverse_proxy 127.0.0.1:8787
	}

	handle {
		reverse_proxy 127.0.0.1:3000
	}
}
```

子路径模式要在安装时选 `2`（或 `BASE_PATH=/photos`），服务端才会给面包屑、排序、翻页链接加上前缀。

**为什么不能用 `handle_path`**：它会把 `/photos` 从路径里剥掉再转发，服务端生成的绝对链接就少了前缀，点进子目录直接 404。

向导对子路径模式只打印片段（把 `handle` 粘进已有站点块内部），不改你的现有配置——因为同地址的第二个站点块会被 Caddy 判为 `ambiguous site definition`，自动改容易把你的站点搞坏。

### 加密码

```bash
caddy hash-password --plaintext '你的密码'
```

```caddyfile
photos.example.com {
	basicauth {
		alice $2a$14$....
	}
	encode zstd gzip
	reverse_proxy 127.0.0.1:8787
}
```

## 不接反代：直接用 IP:端口

可以，但要改监听地址——默认只绑 `127.0.0.1`，外部连不上。

```ini
HOST=0.0.0.0
PORT=8787
```

菜单里选 5，把「监听地址」填 `0.0.0.0` 即可，改完自动重启。然后访问 `http://服务器IP:8787/`。

三个检查点，按顺序排除：

```bash
ss -ltn | grep 8787                  # 应显示 0.0.0.0:8787 或 *:8787，而不是 127.0.0.1:8787
curl -I http://服务器内网IP:8787/      # 同网段其它机器能通
curl -I http://公网IP:8787/           # 外网能通
```

注意：

- 服务器有防火墙要放行（`ufw allow 8787/tcp`、`firewall-cmd --add-port=8787/tcp --permanent`），云厂商安全组也要开。
- 如果机器在 NAT 后面（LXD 容器、家宽、共享 IP 主机），还要在**宿主机**做端口映射，否则外面看到的这个端口不是给你的。
- 裸 HTTP 没有加密也没有密码，别长期挂着；能用 Caddy 就上 Caddy（自动 HTTPS），要密码见下面的 basicauth。

## 权限（最常见的坑）

Node 进程必须对 `/home/photos` **每一层**都有 `r-x`：

```bash
namei -l /home/photos/2024/a.jpg
sudo -u 服务用户 test -r /home/photos/2024/a.jpg && echo ok
```

向导默认用照片目录的属主用户运行，一般不会踩坑；如果 `/home/xxx` 是 `700` 而服务跑在别的用户下，会显示空目录。要么换运行用户，要么 `chmod o+x /home/xxx`（只给执行权限，不给列目录）。

## 接口

| 参数 | 说明 |
| --- | --- |
| `?sort=name` / `size` / `date` | 排序字段，默认 `name`（目录始终在文件前） |
| `?order=asc` / `desc` | 排序方向 |
| `?page=2` | 翻页，每页 500 |
| `?json=1` | 同路径返回 JSON |
| `?download=1` | 仅文件有效，强制下载 |

```bash
curl "https://photos.example.com/2024/?json=1"
curl "https://photos.example.com/__api/list?prefix=2024/&limit=100"
```

```json
{
  "path": "/2024/",
  "prefix": "2024/",
  "sort": "name",
  "order": "asc",
  "count": 2,
  "total": 2,
  "page": 1,
  "pages": 1,
  "truncated": false,
  "next": null,
  "entries": [
    { "name": "旅行", "path": "/2024/旅行/", "type": "directory", "url": "/2024/%E6%97%85%E8%A1%8C/" },
    { "name": "a.jpg", "path": "/2024/a.jpg", "type": "file", "size": 1394311,
      "lastModified": "2026-01-02T03:04:05.000Z", "url": "/2024/a.jpg" }
  ]
}
```

## 行为细节

- **Range**：`bytes=start-end`、`bytes=-N` 都支持，越界返回 416，视频可拖进度条。
- **缓存**：文件用 `ETag + Last-Modified`，命中 304；目录页默认 30 秒。
- **中文文件名**：列表、下载（`filename*=UTF-8''`）、JSON 都正常。
- **安全**：`..`、`%2e%2e`、`\0` 一律 400；软链接指到 `/home/photos` 外面时不展示、不读取。
- **只读**：没有上传接口，加照片用 `rsync -av ./本地照片/ user@vps:/home/photos/2026/`。

## 常见问题

**`curl | bash` 时怎么还能交互？** 脚本检测到 stdin 是脚本本身，会自动改读 `/dev/tty`，所以问答正常；真正的无终端环境（如 CI）下请用 `NONINTERACTIVE=1`。

**装 Node 失败 / 太慢**：脚本用 NodeSource 官方源，国内网络可在装好后改用镜像，或提前手动装好 Node 18+，脚本检测到就跳过。

**子路径下点文件夹跳回根**：`BASE_PATH` 没设，或 Caddy 用了 `handle_path`。

**Caddy 报 `ambiguous site definition`**：同一个域名出现了两个站点块，删掉旧的或用向导的标记块（`# >>> photo-directory >>>` 到 `# <<< photo-directory <<<`）覆盖。

**自检失败**：`journalctl -u photo-directory -n 50 --no-pager`，多数是 node 路径不对。

## 可选：push 后自动部署

`.github/workflows/deploy.yml` 已写好，配 `SSH_HOST` / `SSH_USER` / `SSH_KEY`（可选 `SSH_PORT`）四个 Secret，并在 VPS 上给部署账号一条免密规则：

```bash
echo "$USER ALL=(root) NOPASSWD: /bin/systemctl restart photo-directory" \
  | sudo tee /etc/sudoers.d/photo-directory && sudo chmod 440 /etc/sudoers.d/photo-directory
```

不需要就删掉这个文件。
