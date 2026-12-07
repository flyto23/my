# my

**mieru + Snell v6 + NaiveProxy 三合一自建代理脚本。**

一台 Debian / Ubuntu VPS，运行一次脚本，同时装好三种协议，统一生成客户端配置，统一用 `my` 命令管理。

## 特点

- 一次安装 mieru（mita）、Snell v6、NaiveProxy（Caddy）
- 安装时依次询问三种协议的端口、账号、密码等参数，全部可自定义
- 三种协议的节点合并在同一个 mihomo YAML 里，另外分别生成 sing-box JSON 和 mieru 专用 JSON
- 只有一个快捷命令：`my`
- 统一的配置目录：`/etc/my`
- 安装结束只显示分享链接和配置文件位置，不打印密码明细、不显示二维码
- 一键卸载：服务、程序、配置、防火墙端口、`my` 命令和脚本本身全部清理

## 支持环境

| 项目 | 要求 |
|------|------|
| 系统 | Debian 11+ / Ubuntu 20.04+ |
| 架构 | `x86_64`（当前仅支持 amd64） |
| 权限 | root |
| 依赖 | systemd、curl（缺依赖时脚本自动用 apt 安装） |

> 脚本会检测系统里是否已有 `mita`、`mieru`、`caddy`、`snell-server`。如果已有，会拒绝安装，避免覆盖现有配置。请先手动卸载旧版本。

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

> 交互提示里方括号中的内容是默认值，直接回车即可使用；脚本会把实际采用的值回显出来，方便确认。

## 三种协议能放在同一个配置文件里吗？

可以。mihomo（Clash Meta）支持在同一个文件里放多种协议，`proxies` 列表里可以同时有 mieru、Snell、NaiveProxy。本脚本会生成三份客户端配置：

| 文件 | 内容 | 适用客户端 |
|------|------|------------|
| `/etc/my/client.yaml` | mihomo / Clash Meta，包含 mieru、Snell、NaiveProxy 全部节点 | mihomo、Clash Meta、支持 Clash 配置的客户端 |
| `/etc/my/sing-box.json` | sing-box，包含 Snell、NaiveProxy 节点 | sing-box 1.14+ 主线 |
| `/etc/my/mieru.json` | sing-box 格式，仅包含 mieru 节点 | Hiddify、mbox 等支持 mieru 出站的 sing-box 分支 |
| `/etc/my/share.txt` | 分享链接（`mierus://`、`snell://`、`naive://`、`naive+https://`），以及每行一条的 Throne 单节点 JSON | 任意 |

说明：

- sing-box 主线目前没有 mieru 出站，所以 `sing-box.json` 里不放 mieru，避免整份配置无法加载。
- mieru 单独放在 `mieru.json`，给支持 mieru 的 sing-box 分支使用；也可以直接用 `client.yaml` 或分享链接。
- 三份文件互不依赖，按客户端能力选一份导入即可。

### mihomo YAML 混放注意事项

多协议混放在一个 YAML 里时，只要有一个节点的 `type` 或字段不被客户端识别，整份配置就可能校验失败。建议逐项确认：

- **mieru**：`transport` 用 `TCP`，`multiplexing` 建议 `MULTIPLEXING_LOW`；客户端需支持 `type: mieru`。
- **Snell**：必须 `version: 6`，`mode` 与服务端一致（`default` / `unshaped` / `unsafe-raw`）；`udp: true` 需要客户端支持 Snell v6 的 UDP。
- **NaiveProxy**：`sni` 填对应域名，默认校验证书；只有使用自签证书时才考虑加 `skip-cert-verify: true`，正常 Let's Encrypt 证书不要开。
- **UDP**：`udp: true` 只是允许 UDP 转发，实际是否可用取决于协议和服务端；不支持时客户端会自动回退 TCP。
- 客户端版本较旧、缺少某个协议支持时，先注释掉对应节点再导入，避免一个节点拖垮整份配置。

## 文件位置

| 路径 | 说明 |
|------|------|
| `/usr/local/bin/my` | 管理命令 |
| `/etc/my/state.env` | 服务端参数（600 权限） |
| `/etc/my/client.yaml` | mihomo 客户端配置（三协议） |
| `/etc/my/sing-box.json` | sing-box 客户端配置（Snell + NaiveProxy） |
| `/etc/my/mieru.json` | mieru 专用 sing-box 配置（需支持 mieru 的分支） |
| `/etc/my/share.txt` | 分享链接汇总 |
| `/etc/my/snell.conf` | Snell 服务端配置 |
| `/etc/my/Caddyfile` | NaiveProxy 服务端配置 |
| `/etc/my/www/` | NaiveProxy 伪装网页 |

第三方程序本身的位置：`mita` 由系统包管理，`snell-server` 在 `/usr/local/bin`，`caddy` 在 `/usr/bin`。本脚本生成的统一配置都在 `/etc/my`；mita 自己的服务端配置由 mita 自己管理（默认在 `/etc/mita`），脚本通过 `mita replace config` 写入，无需手工维护。

> 客户端配置在安装完成、修改配置时生成/刷新；「2. 配置信息」只读取并显示现有文件，不会重写；只有在文件缺失时才会先询问是否生成。日常打开 `my` 菜单不会改动这些文件。

## 卸载

运行 `my`，选择 `4. 卸载脚本`，输入 `y` 确认。

会删除：

- `mita` 服务与软件包（以及可能误装的 `mieru` 客户端包）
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
- mieru 服务端命令是 `mita`，安装包为 `mita_<版本>_amd64.deb`；`mieru_<版本>_amd64.deb` 只是客户端。若安装失败提示 mieru，可先执行 `command -v mita` 确认服务端是否装好。
- 安装中途失败时，已成功的组件会保留；重新运行 `my` 不会重复下载，失败的部分会再次尝试。

## 许可证

[GPL-3.0](LICENSE)
