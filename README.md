# ss2anytls-autodeploy

一键在公网服务器 B（中转）和服务器 C（出口）之间部署 SS → AnyTLS 隧道。
Autodeploy ss-anytls tunnel between server B (relay) &amp; C (exit).

```
用户 ──SS-2022──▶ B (中转, sing-box) ──AnyTLS──▶ C (出口) ──▶ 互联网
```

## 脚本一览

| 脚本 | 部署位置 | 内核 | 说明 |
| --- | --- | --- | --- |
| `autodeploy.sh` | B 和 C | sing-box | 主脚本：B 端 SS-2022 入站 + AnyTLS 出站；C 端 AnyTLS 入站 |
| `anytls-exit.sh` | 仅 C | anytls-go | C 端的另一种选择，**支持 padding scheme 定时轮换且不断连**（systemd，amd64 / arm64） |
| `autodeploy-reality.sh` | B 和 C | sing-box | 变体：B → C 之间改用 VLESS + Reality + Vision |
| `autodeploy-alpine.sh` | 仅 C | anytls-go | Alpine Linux（OpenRC）ARM64 出口，不含 padding 轮换 |
| `ss2022-exit.sh` | 仅 C | shadowsocks-rust | C 端改用 SS-2022 出口，**不依赖 sing-box**，自动安装 shadowsocks-rust 最新正式版（systemd，amd64 / arm64） |

B 端始终使用 `autodeploy.sh`；C 端可以在 `autodeploy.sh` 的 `[2] C (Exit)` 和 `anytls-exit.sh` 之间任选其一，两者都与 B 端兼容。

## 快速开始

```bash
curl -O https://raw.githubusercontent.com/Cyli00/ss2anytls-autodeploy/refs/heads/main/autodeploy.sh
chmod +x autodeploy.sh
bash autodeploy.sh
```

### 模式说明

- **[1] B (Relay)**：中转服务器，运行 SS-2022 入站，通过 AnyTLS 出站连接到服务器 C
- **[2] C (Exit)**：出口服务器，运行 AnyTLS 入站，需要公网 IP

### 建议流程

1. **在服务器 C** 运行脚本，选择 `[2] (Exit)`，按提示设置端口和 Tag
   （如需 padding 轮换，改为运行 `anytls-exit.sh`，见下文）
2. 复制显示的 IP、Port、Password（以及 AnyTLS URI）
3. **在服务器 B** 运行脚本，选择 `[1] (Relay)`
4. 粘贴 C 的信息，设置本地端口和节点名称（C 使用 `anytls-exit.sh` 时，SNI 留空即可）
5. 获得 SS URI 链接，分享给用户直接导入客户端

### 输出说明

- **C 端（Exit）**：输出 AnyTLS URI（`anytls://`），可直接导入支持 sing-box URI 的客户端
- **B 端（Relay）**：输出 Shadowsocks URI（`ss://`），用户可直接导入客户端使用

### 功能特性

- 支持多次运行，添加多个入站/路由
- 自签 TLS 证书，无需域名
- 可选 SNI Server Name 配置
- 自动检测端口和 Tag 冲突，支持覆盖
- 输出 URI 一键导入链接

### 安全提示：sing-box 自带的示例入站

sing-box 的安装包自带一份示例配置，里面有一个监听 8080 端口的 Shadowsocks 入站，**密码写死在安装包里，所有机器都一样**。旧版的 `autodeploy.sh` 和 `autodeploy-reality.sh` 会把线路追加到这份配置里，示例入站也就一直开着：只要防火墙放行了 8080，任何人都能拿这台机器当代理。脚本自己添加的线路不受影响，它们的密码都是随机生成的。

现在两个脚本都会处理：

- **新机器**：不再沿用示例配置。
- **已部署的机器**：下载最新的脚本运行一次。显示菜单之前就会自动移除示例入站并重启 sing-box，看到菜单后直接回车退出即可。其他线路的端口和密码不变。

检查是否已经关闭（没有输出就是已关闭）：

```bash
ss -lntp | grep ':8080 .*sing-box'
```

## SS-2022 出口端（ss2022-exit.sh）

在 C 端用 [shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust) 的 `ssserver` 提供 SS-2022 入站，B → C 之间走 SS-2022 而不是 AnyTLS。

```
用户 ──SS-2022──▶ B (中转, sing-box) ──SS-2022──▶ C (出口, ssserver) ──▶ 互联网
```

```bash
curl -O https://raw.githubusercontent.com/Cyli00/ss2anytls-autodeploy/refs/heads/main/ss2022-exit.sh
bash ss2022-exit.sh            # 安装 / 重装（保留端口、加密方式和密钥）
```

- **版本**：每次安装都通过 GitHub 查询 shadowsocks-rust 最新正式版（API 限流时改从 `releases/latest` 的跳转地址解析，都失败时回退到脚本内置版本）。下载的是静态链接的 musl 构建，不受系统 glibc 版本影响，并用 release 自带的 `.sha256` 校验。指定版本：`SS_VERSION=v1.24.0 bash ss2022-exit.sh`。
- **加密方式**：`2022-blake3-aes-128-gcm`（默认，与 B 端一致）、`2022-blake3-aes-256-gcm`、`2022-blake3-chacha20-poly1305`。密钥按加密方式随机生成（16 / 32 字节 base64）；手动输入时会校验 base64 格式和解码后的长度。
- **TCP + UDP**：以 `tcp_and_udp` 模式监听，防火墙（ufw / firewalld）同时放行两种协议。有 IPv6 时监听 `::`（同时接受 IPv4），否则监听 `0.0.0.0`。
- **权限**：以专用系统用户 `ss-rust` 运行，只保留 `CAP_NET_BIND_SERVICE`；容器类 VPS 上受限模式启动失败时，自动改用 root 模式。
- **输出**：IP / 端口 / 加密方式 / 密钥、SIP002 格式的 `ss://` 链接，以及可直接粘到 B 端 sing-box `outbounds` 里的 `shadowsocks` 出站片段。

> `autodeploy.sh` 的 B 端模式目前只会生成 AnyTLS 出站。C 端使用本脚本时，需要把输出的 sing-box 出站片段手动加入 B 端 `/etc/sing-box/config.json` 的 `outbounds`，并在 `route.rules` 中把对应入站指向它。

无人值守安装（所有变量都可选，未指定的会询问）：

```bash
PORT=8388 METHOD=2022-blake3-aes-128-gcm PASSWORD="$(head -c 16 /dev/urandom | base64)" bash ss2022-exit.sh
```

管理命令：

```bash
bash ss2022-exit.sh info       # 连接信息 / URI / sing-box 片段
bash ss2022-exit.sh update     # 升级 ssserver 到最新正式版（保留配置，已是最新则不重启；FORCE=1 强制重装）
bash ss2022-exit.sh version    # 当前 ssserver 版本
bash ss2022-exit.sh status
bash ss2022-exit.sh log
bash ss2022-exit.sh uninstall
```

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/ssserver` | shadowsocks-rust 服务端 |
| `/etc/ss2022-exit/config.env` | 端口、加密方式、密钥（root，权限 600） |
| `/etc/ss2022-exit/config.json` | ssserver 配置（root:ss-rust，权限 640） |
| `ss2022-exit.service` | systemd 服务 |

## 出口端 padding scheme 定时轮换（anytls-exit.sh）

AnyTLS 用 padding scheme 控制每个会话开头若干个包的长度，以掩盖"TLS 套 TLS"的特征。上游默认的 scheme 是公开的，而且含有定长包（例如认证包恒为 64 字节）。`anytls-exit.sh` 默认**每 30 分钟**自动更换一次，也可以改为每天固定时间点。

```bash
curl -O https://raw.githubusercontent.com/Cyli00/ss2anytls-autodeploy/refs/heads/main/anytls-exit.sh
bash anytls-exit.sh            # 安装 / 重装（保留端口、密码和当前 scheme）
```

### 工作原理

- **只需要更新服务端。** 客户端每次新建会话都会上报自己当前 scheme 的 md5，服务端发现不一致，就通过 `cmdUpdatePaddingScheme` 下发新方案，之后的新会话都会使用它。B 端 sing-box、直连 C 端的 mihomo 都不需要任何改动，轮换频率也不受客户端限制。
- **轮换不断连。** 安装的是本仓库 CI 构建的 anytls-go（上游 v0.0.13 + [`patches/anytls-go-sighup-reload.patch`](patches/anytls-go-sighup-reload.patch)），收到 SIGHUP 时热加载 scheme 文件，已建立的连接不受影响。相比之下，sing-box 的 reload 会关闭并重建整个实例，所有连接都会断开。
- **出错不生效。** 每份新 scheme 都先经过严格校验，不合格就保留当前 scheme；之后才写入文件并热加载。
- **开机补跑也安全。** 按固定时间点轮换时，timer 设了 `Persistent=true`，停机错过的轮换会在开机后补跑。为防止 SIGHUP 在服务刚启动、还没注册信号处理器时到达：补丁把信号注册放在 `main()` 第一行；轮换前会等服务进程至少运行 3 秒；服务配置了 `RestartForceExitStatus=SIGHUP`，万一被 SIGHUP 终止也会被自动拉起。
- **定时与手动轮换不会冲突。** `rotate` 和 `pool` 用 `flock` 串行执行。

### 管理命令

以下命令都需要 root 权限：

```bash
bash anytls-exit.sh padding    # 查看当前 scheme、md5、是否支持热加载、下次轮换时间
bash anytls-exit.sh rotate     # 立即轮换一次
bash anytls-exit.sh log        # 服务与轮换日志
bash anytls-exit.sh info       # 连接信息 / URI
bash anytls-exit.sh status
bash anytls-exit.sh uninstall

anytls-padding gen             # 生成一份随机 scheme 打印出来（不应用）
anytls-padding validate FILE   # 校验 scheme 文件
anytls-padding pool [N]        # 重新生成 N 份固定 scheme（pool 模式用）
```

### 轮换模式

安装时选择，保存在 `/etc/anytls/config.env` 的 `PADDING_MODE` 中：

- `random`（默认）：每次轮换时现场随机生成一份新 scheme。
- `pool`：安装时在服务器本机随机生成 5 份固定 scheme（`scheme-01.txt` ~ `scheme-05.txt`），按文件名顺序轮流使用。
  - 只识别 `/etc/anytls/padding-pool/` 下名为 `scheme-*.txt` 的文件，可以手动编辑、增删，也可以用 `anytls-padding pool [N]` 整体重新生成（先全部生成并校验通过，才替换旧池）。
  - 池中至少要有 2 份。如果轮到的那份被手动改坏、没通过校验，轮换会保留当前 scheme，并且一直停在这里，直到你修好那份文件。用 `anytls-padding validate` 可以先检查。

固定 scheme 不放在仓库里：仓库是公开的，写进去就等于公开了特征。

### 自定义轮换时间

二选一，重新运行安装即可切换：

```bash
ROTATE_INTERVAL=30 bash anytls-exit.sh                                    # 每隔 30 分钟（默认）
ROTATE_TIMES="06:00 15:00" ROTATE_TZ=Asia/Shanghai bash anytls-exit.sh    # 每天固定时间点
```

- 设置会保存到 `config.env`，以后重装时如果没有再传这些变量，会沿用上次的值。所以**早先按 06:00 / 15:00 安装的 C 端，需要带上 `ROTATE_INTERVAL=30` 重新运行一次**才会改为每 30 分钟。
- `ROTATE_INTERVAL` 的单位是分钟，取 5 ~ 1440 的整数。从 timer 启动时开始计时，不对齐整点，也与时区无关。
- 按间隔轮换需要补丁版的热加载。退回上游原版时，每次轮换都会断开现有连接，所以会自动改用固定时间点；间隔设置仍然保留，装回补丁版后恢复。
- `ROTATE_TIMES` 是空格分隔的 `HH:MM`（24 小时制）；`ROTATE_TZ` 必须是 `UTC` 或 `/usr/share/zoneinfo/` 下存在的时区名。格式不对或时区拼错（例如 `Asia/ShangHai`）会直接报错退出，不会悄悄按 UTC 计算。
- 时区写进 systemd timer（`OnCalendar=... Asia/Shanghai`）。老版本 systemd 不支持时区写法时，会换算成服务器本地时间；遇到夏令时切换，需要重新运行安装。

### scheme 格式与随机生成规则

```
stop=8                             # 只处理第 0 ~ 7 个包
0=86-191                           # 认证包 padding 长度，只能是单一范围
1=152-304                          # 每片 "lo-hi" 表示在范围内随机取长度
2=299-525,c,732-1077,c,475-740     # c：如果数据已经发完，就不再发送后面的填充片
3=111-209,446-632
...
```

随机生成时遵守以下约束（详见 [`anytls-padding.sh`](anytls-padding.sh) 中的注释）：

- `stop` 取 6 ~ 10；不使用定长（`lo == hi`），包括认证包
- 每片不超过 1400 字节：加上 TLS 开销后仍能装进一个 TCP 包，包长才真正由 scheme 决定
- pkt1（settings + 目标地址，实测约 115 ~ 170 字节）取 120 ~ 610
- pkt2（用户的第一个数据包，通常是内层 TLS ClientHello，带后量子密钥交换时约 2KB）切成 4 ~ 6 片，各片最小值之和 ≥ 2000

校验会拒绝以下情况（上游的两个解析器 anytls-go / sing-anytls 都会静默跳过写错的行，所以这一步必须在本地做）：

- 缺少 `stop` 或 `0`；`stop` 不是 1 ~ 32 的十进制整数（含前导零，如 `stop=08`）；键 ≥ `stop`；重复的键
- 空分片（首尾逗号或连续逗号，如 `1=100-200,`）；以 `c` 开头或结尾；连续的 `c`
- 非法分片或范围（需满足 `1 ≤ lo ≤ hi ≤ 16384`）；`0` 不是单一范围
- 空文件、目录等非普通文件；Windows 换行（CRLF，会导致 `stop` 解析失败）；超过 65535 字节

定长分片（`lo == hi`）和超过 1400 字节的分片只给出警告。

### 拒绝 UDP 443（QUIC）

AnyTLS 用 TCP 承载 UDP。QUIC 自带重传和拥塞控制，再套进 TCP 里，一丢包就容易变慢。所以补丁版服务端默认拒绝目标端口为 443 的 UDP（[`patches/anytls-go-reject-quic.patch`](patches/anytls-go-reject-quic.patch)）：浏览器等不到回应，会自动改用 TCP，并在一段时间内不再尝试 QUIC。在服务端拦截，所以 mihomo 等客户端不需要任何改动。

```bash
REJECT_QUIC=0 bash anytls-exit.sh    # 放行
REJECT_QUIC=1 bash anytls-exit.sh    # 拒绝（默认）
```

- 需要使用只走 UDP 443 的应用时（例如监听在 443 端口的 WireGuard 或 Hysteria 2），请放行。
- 设置保存在 `/etc/anytls/config.env` 的 `REJECT_QUIC` 中，重装时沿用。也可以直接改这个值，再执行 `systemctl restart anytls-server`。
- 上游原版不支持，QUIC 会照常转发；安装结束时会提示。

### 服务器上的文件

| 路径 | 说明 |
| --- | --- |
| `/etc/anytls/config.env` | 端口、密码、`PADDING_MODE`、`ROTATE_INTERVAL`、`ROTATE_TIMES`、`ROTATE_TZ`（权限 600） |
| `/etc/anytls/padding.txt` | 当前生效的 scheme，权限 644 以便 nobody 读取（`padding.prev.txt` 为上一份） |
| `/etc/anytls/padding-pool/` | pool 模式的固定 scheme |
| `/usr/local/bin/anytls-padding` | 生成 / 校验 / 轮换工具 |
| `anytls-padding-rotate.timer` / `.service` | 定时轮换 |

### 注意事项

- 补丁版二进制由 [`.github/workflows/build-anytls-reload.yml`](.github/workflows/build-anytls-reload.yml) 构建：上游源码按 commit SHA 锁定，两个架构都检查热加载标记，只有 main 分支会发布到本仓库 Release `anytls-go-v0.0.13-reload`。安装时会校验 sha256。下载失败或指定了 `ANYTLS_VERSION` 时，会退回上游原版，此时轮换改为 restart，**现有连接会断开**。`bash anytls-exit.sh padding` 会显示当前是哪种。
- 补丁版的自签证书是 ECDSA P-256（[`patches/anytls-go-ecdsa-cert.patch`](patches/anytls-go-ecdsa-cert.patch)），上游原版是 RSA-2048。换证书只降低每次握手的 CPU 开销，对小机器或大量新建连接才有意义，不影响传输速度。
- 上游原版收到 SIGHUP 会直接退出，systemd 也不会自动拉起，所以只有补丁版的服务才配置了 `ExecReload`。
- B 端 sing-box 重启后，第一个会话仍使用默认 scheme，被服务端纠正后才会更新。这是协议本身的设计。

### 升级 anytls-go 版本

1. 同时修改 workflow 中的 `ANYTLS_REF` 和 `ANYTLS_SHA`（新 tag 对应的 commit）
2. 同步修改 `anytls-exit.sh` 中的 `PATCHED_RELEASE_TAG`
3. 开 PR：[`check.yml`](.github/workflows/check.yml) 会检查补丁能否应用到新 commit 并通过编译和测试、内嵌工具是否与 `anytls-padding.sh` 一致，并跑 shellcheck
4. 合并到 main 后，CI 会自动构建并发布新的 Release

修改 `anytls-padding.sh` 时，记得同步更新 `anytls-exit.sh` 中 `PADDING_TOOL_EOF` 之间的内嵌副本，两者必须逐字节一致（`check.yml` 会检查）。
