# Shadowsocks 一键安装与多用户管理

支持 Alpine Linux 稳定版（OpenRC）和 Debian 12 及以上正式版本（systemd）。Alpine 使用与系统版本匹配的 community 软件包。Debian 支持 amd64、arm64，下载官方 shadowsocks-rust v1.25.0 的 musl 二进制并验证脚本内固定的 SHA-256。

## 安装或升级

在服务器上以 root 执行以下命令。

```sh
f=$(mktemp) && wget -O "$f" https://raw.githubusercontent.com/brian952700/alpine-shadowsocks/main/install.sh && sh "$f"
```

- **首次安装**在交互终端依次询问监听端口、加密方式、监听地址、密码和公网地址。直接回车采用默认值。主用户为 `admin`，默认端口 `22335`，加密方式 `aes-256-gcm`。密码输入隐藏，留空自动生成 48 位十六进制随机密码。
- **已有安装**默认保留用户、端口、密码、监听地址及加密方式，更新本地管理脚本。安装时检查所有用户的配置。依赖和程序已满足要求时跳过下载。服务已运行且无需应用变更时保留现有进程。
- **安装完成**会显示主用户的 `ss://` 导入链接。链接包含密码，请勿将终端截图或链接公开。运行 `ss` 进入管理菜单。

默认监听 `::`，使用 `ipv6_only: false` 和 `tcp_and_udp`。系统需要启用 IPv6。仅使用 IPv4 的主机请在安装时填 `0.0.0.0`。请按需放行云安全组、主机防火墙和 NAT 映射中的 TCP、UDP 端口。脚本不会修改这些网络规则。

## 管理菜单

在 root 交互终端执行 `ss`。带参数的 `ss -lntup` 等命令仍调用系统工具。已有自定义 `/usr/local/bin/ss` 时会保留它，菜单可用 `sh /etc/ss-alpine/manage.sh menu` 打开。

| 编号 | 功能 | 操作说明 |
| --- | --- | --- |
| 1 | 用户和链接 | 直接列出所有启用用户的名称及完整链接，链接备注包含用户名 |
| 2 | 新增用户 | 输入用户名，接受建议的空闲端口或自行指定，密码留空则随机生成 |
| 3 | 修改用户 | 按编号选择，可改名、改密、改监听端口、设置公网映射端口或查看链接 |
| 4 | 删除用户 | 选编号后确认，主用户不能删除 |
| 5 / 6 / 7 | 启动、停止、重启 | 停止前需确认，启动和重启后核对服务进程及各用户的 TCP / UDP 监听 |
| 8 | 查看日志 | 查看最近一次操作及可用的系统服务日志 |
| 9 | 公网地址 | 保存域名或 IP，或恢复自动查询并刷新缓存 |
| 10 | 检查更新 | 比较本机管理脚本和仓库 main 的内容，有差异时显示升级命令 |
| 11 | 备份与恢复 | 备份当前配置，或选择上次验证通过的配置、近期备份恢复 |
| 12 | 卸载 | 确认后移除服务和脚本管理的菜单入口，保留程序、配置和备份 |
| 0 | 退出 | 子菜单中返回上一级 |

修改用户名、分享地址或公网端口不会重启服务。运行期间增删用户、改密、改监听端口或恢复不同的配置会重启服务，现有连接可能短暂中断。服务停止时，修改会保存，等下次启动再应用。每个新增的监听端口都需要独立放行。

### NAT 和公网地址

例如主机监听 `22335`，公网通过 `ss.example.com:443` 访问。先在供应商面板将公网 443 映射到主机 22335，再在菜单第 9 项保存 `ss.example.com`，第 3 项选择用户并把公网端口设置为 `443`。生成的链接将使用 `ss.example.com:443`，监听仍为 `22335`。设置公网端口时回车可恢复跟随监听端口。

所有用户共用一个公网地址。首次安装填入的域名或 IP 会保存。未指定地址时，通过 HTTPS 向 ipify 查询公网 IP，先 IPv4 再 IPv6，每次最多 5 秒，成功结果缓存 10 分钟。查询不发送用户密码。IPv6 地址输入时不用方括号，生成链接时自动添加。

## 脚本参数与命令

以下安装示例使用上面下载命令在同一个终端中设置的 `$f`，也可直接将其替换为已下载的脚本路径。需要自定义首次安装时，先仅执行下载步骤。

```sh
f=$(mktemp) && wget -O "$f" https://raw.githubusercontent.com/brian952700/alpine-shadowsocks/main/install.sh
SS_HOST=ss.example.com SS_PORT=22335 SS_PUBLIC_PORT=443 sh "$f" --non-interactive
```

| 参数 | 作用 |
| --- | --- |
| `--interactive` / `--non-interactive` | 强制交互或跳过询问。首次安装无终端时默认跳过 |
| `SS_PORT` / `SS_PUBLIC_PORT` | 首次安装的监听端口（1024–65535）及公网端口（1–65535） |
| `SS_PASSWORD` / `SS_METHOD` | 首次安装的密码及加密方式，支持 aes-256-gcm、aes-128-gcm、chacha20-ietf-poly1305 |
| `SS_HOST` | 首次安装时保存。已有配置时临时覆盖本次输出的地址 |
| `SS_LISTEN` | 显式设置会修改所有用户的监听地址。例如 `SS_LISTEN=:: sh "$f"` 切换双栈 |
| `SS_REFRESH=1` | 主动刷新软件包或重新下载 Debian 程序 |
| `SS_START=0` | 仅准备文件并设置开机启动，本次不启动或重启。下次正常安装、通过菜单或脚本启动时应用 |
| `NO_COLOR=1` | 关闭彩色提示。重定向输出和 `TERM=dumb` 时也会关闭颜色 |

安装后可以直接调用本机脚本。手工改动配置后请执行 `restart`。

```sh
manager=/etc/ss-alpine/manage.sh
sh "$manager" show
SS_HOST=2001:db8::1234 sh "$manager" show
sh "$manager" status
sh "$manager" start
sh "$manager" stop
sh "$manager" restart
```

## 配置、日志与恢复

服务和运行账号沿用 `ss-alpine`。主配置为 `/etc/ss-alpine/config.json`。脚本检查用户名、监听端口和公网端口是否重复，并校验地址、密码、加密方式和传输模式。安装及管理操作共用 `/run/lock/ss-alpine.install` 目录锁。异常中断后如有残留，请先确认没有相关操作正在运行，再移除空锁目录。

- 自动和手动备份合计保留最近 5 份 `config.json.bak.*`。上次验证通过的配置单独保存为 `config.last-good.json`。备份仅限 root 读取，恢复会替换所有用户及密码。
- 连续多次准备升级时，保留首次准备前的配置、服务文件和可用的 Debian 程序。应用失败时尝试恢复原文件及服务状态。系统包管理器已做的变更不会自动回退。
- `/var/log/ss-alpine/` 保留最近 10 份操作日志。Debian 还可用 `journalctl --no-pager -u ss-alpine -n 50` 查看服务日志。

## 验证范围

GitHub Actions 运行 ShellCheck，并在 Alpine 3.22、Debian 12 和 Debian 13 容器中测试安装、配置迁移、IPv4 / IPv6 TCP 连接和 UDP 监听归属。Debian 容器通过模拟 systemd 操作真实的 ssserver 进程，还测试终端菜单、端口冲突、恢复备份和连续准备升级后的回退。容器不验证真实主机的开机启动、外部防火墙或公网端到端代理连接。

[shadowsocks-rust 官方项目](https://github.com/shadowsocks/shadowsocks-rust)
