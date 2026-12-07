# my

**mieru + Snell v6 + NaiveProxy 三合一自建代理脚本。**

一台 Debian / Ubuntu VPS，运行一次脚本，同时装好三种协议，统一生成客户端配置，统一用 `my` 命令管理。

## 特点

- 一次安装 mieru（mita）、Snell v6、NaiveProxy（Caddy）
- 安装时依次询问三种协议的端口、账号、密码等参数，全部可自定义
- 三种协议的节点合并在同一个 mihomo YAML 里，另外生成一份 sing-box JSON（Snell + NaiveProxy）
- 只有一个快捷命令：`my`
- 统一的配置目录：`/etc/my`
- 安装结束只显示分享链接和配置文件位置，不打印密码明细、不显示二维码
- 一键卸载：服务、程序、配置、防火墙端口、`my` 命令和脚本本身全部清理

## 支持环境

| 项目 | 要求 |
|------|------|
| 系统 | Debian 11+ / Ubuntu 20.04+ |
| 架构 | `x86_64` / `arm64`（arm64 的 NaiveProxy Caddy 会现场编译，较慢） |
| 权限 | root |
| 依赖 | systemd、curl（缺依赖时脚本自动用 apt 安装） |

> 脚本会检测系统里是否已有 `mita`、`caddy`、`snell-server`。如果已有，会拒绝安装，避免覆盖现有配置。请先手动卸载旧版本。

## 安装

```bash
curl -fsSL -o my.sh https://raw.githubusercontent.com/flyto23/my/main/my.sh
sudo bash my.sh
```

不要用 `curl ... | bash`，安装过程需要交互输入。

安装完成后：

```bash
my
```

## 主菜单

```text
1. 更新脚本
2. 配置信息
3. 修改配置
4. 卸载脚本
0. 退出脚本
```

- **更新脚本**：从本仓库拉取最新 `my.sh` 并替换 `my` 命令
- **配置信息**：只显示分享链接 + 配置文件存放位置
- **修改配置**：分别修改 mieru / Snell / NaiveProxy 的参数，自动重启服务并重新生成客户端配置
- **卸载脚本**：删除所有由本脚本产生的服务和文件

## 三种协议能放在同一个配置文件里吗？

可以。mihomo（Clash Meta）支持在同一个文件里放多种协议，`proxies` 列表里可以同时有 mieru、Snell、NaiveProxy。本脚本会生成：

| 文件 | 内容 |
|------|------|
| `/etc/my/client.yaml` | mihomo / Clash Meta 配置，包含 mieru、Snell、NaiveProxy 全部节点 |
| `/etc/my/client.json` | sing-box 配置，包含 Snell、NaiveProxy 节点 |
| `/etc/my/share.txt` | 所有分享链接（`mierus://`、`snell://`、`naive://`、`naive+https://`） |

说明：sing-box 主线目前没有 mieru 出站，所以 JSON 里不放 mieru 节点，以免整个配置无法加载；mieru 请用 `client.yaml` 或 `share.txt` 里的链接。支持 mieru 的客户端（如 Hiddify）也可以直接导入 `client.yaml`。

客户端按需导入 YAML 或 JSON 即可，不需要分别维护三份配置。

## 文件位置

| 路径 | 说明 |
|------|------|
| `/usr/local/bin/my` | 管理命令 |
| `/etc/my/state.env` | 服务端参数（600 权限） |
| `/etc/my/client.yaml` | 统一 mihomo 客户端配置 |
| `/etc/my/client.json` | 统一 sing-box 客户端配置 |
| `/etc/my/share.txt` | 分享链接汇总 |
| `/etc/my/snell.conf` | Snell 服务端配置 |
| `/etc/my/Caddyfile` | NaiveProxy 服务端配置 |
| `/etc/my/www/` | NaiveProxy 伪装网页 |

第三方程序本身的位置：`mita` 由系统包管理，`snell-server` 在 `/usr/local/bin`，`caddy` 在 `/usr/bin`。本脚本生成的统一配置都在 `/etc/my`；mita 自己的服务端配置由 mita 自己管理（默认在 `/etc/mita`），脚本通过 `mita replace config` 写入，无需手工维护。

## 卸载

运行 `my`，选择 `4. 卸载脚本`，输入 `y` 确认。

会删除：

- `mita` 服务与软件包
- Snell 服务、二进制、配置、`snell` 系统用户
- Caddy 服务、软件包、NaiveProxy 配置、证书目录
- `/etc/my` 全部内容
- 防火墙中放行的端口
- BBR 配置、临时文件
- `my` 命令、当前脚本及常见位置的脚本副本

## 注意事项

- NaiveProxy 必须有域名，并提前把域名解析到 VPS；Cloudflare 请使用「仅限 DNS / 灰云」。
- 云厂商控制台的「安全组 / 防火墙」脚本改不到，请自行放行三种协议对应的 TCP 端口。
- Snell v6 的客户端必须使用 `version = 6`，并且 `mode` 与服务端一致。
- 配置文件中含密码，请勿公开分享。
- 服务器时间偏差过大会导致 mieru 连不上，脚本会尝试开启 NTP。

## 许可证

[GPL-3.0](LICENSE)
