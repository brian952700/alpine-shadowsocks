# Shadowsocks 一键安装（Alpine / Debian 12+）

支持 Alpine Linux 稳定版（OpenRC），以及 Debian 12 及以上正式版本（systemd）。Debian 支持 amd64、arm64，使用官方 shadowsocks-rust v1.25.0 的 musl 二进制，并使用脚本内固定的 SHA256 核对下载包；Alpine 使用匹配系统版本的官方 community 软件包。

## 一键安装

以 root 执行：

```sh
wget -O /tmp/ss-install.sh https://raw.githubusercontent.com/brian952700/alpine-shadowsocks/main/install.sh && sh /tmp/ss-install.sh
```

默认配置：

```json
{
  "server": "::",
  "server_port": 22335,
  "method": "aes-256-gcm",
  "password": "<随机生成>",
  "mode": "tcp_and_udp",
  "timeout": 300,
  "ipv6_only": false
}
```

`::` 配合 `ipv6_only:false` 同时接收 IPv6 和 IPv4，支持 TCP/UDP。主机必须启用 IPv6；脚本不会修改内核网络设置。首次安装默认随机生成 48 位十六进制密码，安装完成后可通过导入链接使用。

## 自定义与连接链接

```sh
SS_PORT=22335 SS_METHOD=aes-256-gcm SS_PASSWORD=你的密码 SS_HOST=你的公网域名 sh /tmp/ss-install.sh
SS_HOST=2001:db8::1234 sh /tmp/ss-install.sh show
```

安装完成后会自动查询公网 IP 并输出可导入客户端的 `ss://` 链接：优先查询 IPv4，失败后查询 IPv6。查询使用 ipify HTTPS 服务（api.ipify.org / api6.ipify.org），每次最多5秒，不发送密码。

可通过 SS_HOST 指定公网域名、IPv4 或不带方括号的 IPv6，设置后不再查询公网 IP。NAT 服务器请指定对外地址，并确认默认端口与公网映射端口一致。链接包含密码。查询失败时，可按提示设置 SS_HOST 后重新执行 show。

首次安装可设置 SS_PORT、SS_METHOD、SS_PASSWORD。安装时可通过 SS_LISTEN 设置监听地址，应用于新配置和已有配置：

```sh
SS_LISTEN=0.0.0.0 sh /tmp/ss-install.sh
```

以上适合未启用 IPv6 的主机，仅监听 IPv4。

## 升级已有安装

重新下载并运行脚本。保留原端口、密码、加密方式；已有监听地址和 IPv6 设置也会保留。需要把旧配置切换为双栈时，运行 `SS_LISTEN=:: sh /tmp/ss-install.sh`。安装成功后，旧配置保存在同目录的 `config.json.bak.*`。

依赖齐全时会跳过软件包刷新。Debian 检查本地二进制版本，缺失或版本不匹配时下载并校验发布包。想重新下载或刷新软件包时，可运行 `SS_REFRESH=1 sh /tmp/ss-install.sh`。运行中的服务只在程序、配置或服务文件需要更新时重启。安装会确认服务进程已打开配置要求的 TCP/UDP 端口。

升级失败时，脚本尝试恢复它替换的配置、服务文件和 Debian 二进制，并恢复原服务状态。APT/APK 已安装或更新的系统软件包由包管理器管理。脚本通过 `/run/lock/ss-alpine.install` 串行执行安装和服务操作。若进程被强制终止且锁目录仍在，请先确认没有相关操作运行，再移除空的锁目录。

为兼容原安装，两种系统沿用服务名 `ss-alpine`、用户 `ss-alpine` 和配置路径 `/etc/ss-alpine/config.json`。

## 管理

```sh
sh /tmp/ss-install.sh status
sh /tmp/ss-install.sh restart
sh /tmp/ss-install.sh stop
sh /tmp/ss-install.sh start
jq -r .password /etc/ss-alpine/config.json
sh /tmp/ss-install.sh uninstall
```

卸载移除服务，保留配置及程序。Debian 使用 systemd，日志可用 `journalctl -u ss-alpine -e` 查看；Alpine 使用 OpenRC。手工改配置后运行 restart。

`SS_START=0 sh /tmp/ss-install.sh` 只准备文件并设置开机启动。下次正常运行安装脚本时，会启动服务或重启已有进程以应用已准备的变更。

## 网络与验证

放行 IPv4 和 IPv6 防火墙及云安全组中所选端口的 TCP/UDP。NAT 主机还需配置对应的端口映射；脚本不会修改这些规则。IPv6 公网访问需要主机本身拥有可路由 IPv6 地址。

自动检查覆盖 ShellCheck、Alpine、Debian 12 和 Debian 13 中的安装、配置迁移、服务文件生成，以及实际进程的 IPv4/IPv6 TCP 监听。容器检查不验证真实主机的开机启动、外部防火墙或公网端到端代理连接。

参考：[shadowsocks-rust 官方文档](https://github.com/shadowsocks/shadowsocks-rust)。


## 安装界面与可选交互

首次安装在终端中默认询问端口、密码等配置。使用 `--non-interactive` 可跳过询问。终端中按五个步骤显示进度，使用青色标注步骤、绿色标注成功、黄色标注提醒、红色标注错误；重定向输出和 `TERM=dumb` 自动关闭颜色，也可设置 `NO_COLOR=1`。

详细安装输出保存至 `/var/log/ss-alpine/install.log.随机值`（目录仅 root 可访问）。安装失败时显示日志末尾及路径；安装成功时突出配置摘要、完整 SS 链接和常用命令。安装过程不显示服务日志分页器，也不把密码作为独立字段打印；SS 链接本身包含凭据。

需要逐项设置时：

```sh
sh /tmp/ss-install.sh --interactive
```

首次安装可设置端口、加密方式、监听地址、密码和公网地址；回车使用默认值，密码输入隐藏，最后确认后开始安装。已有配置会询问是否保留配置升级，选择取消不会修改安装。非交互终端自动跳过询问，可通过环境变量指定配置。

### 多用户管理

重新下载并运行安装脚本后，在 root 的交互终端输入 `ss` 打开菜单。选第 1 项会直接列出所有用户名和对应导入链接。菜单也可新增用户、修改密码或删除附加用户。主用户默认名为 `admin`，支持改密。导入链接会带上对应的用户名，客户端可将其显示为节点名称。新增用户使用独立端口和密码，密码留空时随机生成。新增端口也需按所用传输模式放行。

修改用户配置时会重启服务，其他用户的连接可能短暂中断。带参数的 `ss` 仍执行系统网络诊断命令。若已有自定义 `/usr/local/bin/ss`，可运行 `sh /etc/ss-alpine/manage.sh menu` 打开菜单。NAT 主机可使用 `SS_HOST=你的公网域名 ss` 生成链接。
