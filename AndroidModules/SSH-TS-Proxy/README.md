# SSH TS Proxy v1.0

**Tailscale 尾网 + SSH 服务端合并模块**，一个 KernelSU 模块、一个 Web 面板
同时管理两件事，不用再在「尾网模块」和「SSH 模块」之间来回切换。

> 署名：**Muse智造**
> 实测设备：**小米 17 Ultra**（KernelSU Next，运行正常）

## 目录内容

| 文件 | 说明 |
| --- | --- |
| `TS-SSH-Gateway-v1.0.zip` | 编译好的模块包，KernelSU / Magisk 里直接刷入 |
| `source/module/` | 模块源码：守护脚本、控制脚本、Web 面板、安装/迁移脚本 |
| `source/src/` | SSH 服务端（sshgw）Go 源码 |

## 功能

### Tailscale 尾网
- tailscaled 守护进程，崩溃自动重启；开机自启，解锁前（BFU）阶段即可拉起
- 面板开关尾网、查看状态 / 尾网 IP / 节点名 / 在线设备（直连或中继）
- 登录：粘贴 auth key，或留空获取登录链接在浏览器授权；已登录不用重复填
- Serve 映射查看（哪些本地服务正通过尾网共享）
- Taildrop 文件收发：选在线设备发送，自动接收落到 Download 目录
- 设置：接受路由、MagicDNS、Shields Up、出口节点、子网路由、网络检测、版本查看
- 尾网日志查看与清理

### SSH 服务端（自写，Go 实现）
- root 公钥登录（推荐）+ 可选密码登录（面板设置，只存盐哈希）
- 默认端口 **2222**，面板可改（1024–65535）；默认只听本机 + 尾网地址，
  可选开启局域网监听
- 授权公钥增删（删除有确认弹窗）、主机指纹查看
- 支持 shell / exec / PTY 终端（含窗口尺寸变化）/ SFTP / `ssh -L` 端口转发
- 认证尝试上限、连接日志、日志自动清理（超限只留尾部，不影响正在写的进程）

### 面板
- 四个页签：Overview / Device / Files / Settings
- 概览上 SSH 下 TS 一整页：开关、连接数、接收/发送、接入状态、Serve 行
- 温度 / CPU 卡（长按看压力、负载、频率、温度详情）
- 日夜间模式（可长按跟随系统）、缓存首帧秒开、下拉刷新
- 敏感信息打码显示（端口、IP、指纹），点按复制仍是完整值，防截图泄露

## 安装

1. 在 KernelSU 里刷入 `TS-SSH-Gateway-v1.0.zip`。
2. 首次安装会自动迁移旧数据（只复制、不删旧数据）：
   - Shellscaled 尾网状态 → 节点身份、尾网 IP、Serve 配置保持不变，不用重登
   - 旧 SSH 网关配置 → 公钥、密码、主机指纹保持不变
3. 安装脚本会自动停用旧的 shellscaled 与 ssh_gateway 模块（下次重启生效），
   避免两个 tailscaled 抢同一节点身份。
4. 重启手机，打开「SSH TS Proxy」面板，确认尾网已连接、SSH 运行中。

全新安装（没有旧模块）也可以：刷入重启后，在面板里用 auth key 或登录链接
登录尾网，再把你的 SSH 公钥加进授权列表即可。

## 使用方法

### 连 SSH
在尾网内任意设备上：

```bash
ssh -p 2222 root@<手机尾网IP>
```

- 尾网 IP 在面板 Overview 的 TS 卡上看（打码显示，点按复制完整值）。
- 首次连接核对主机指纹与面板里显示的一致再接受。
- 建议只用公钥登录、关掉密码登录；不要把端口暴露到公网。

### 面板操作要点
- **开关**：Overview 两张卡各有开关，关尾网 / 关 SSH / 重启都有二次确认，
  关尾网会立即断开远程连接，操作前想清楚。
- **公钥**：右上角钥匙图标弹窗管理授权公钥与尾网登录；粘贴公钥整行即可，
  折行、带围栏也能自动识别。
- **日志**：SSH 卡右上角日志图标，弹窗内切换 SSH / TS 日志，可分别清除；
  长按日志图标开关自动清理。
- **长按统计**：长按 SSH / TS 开关看双统计、共占用内存与总流量。
- **设备页**：全部尾网设备、搜索、点按复制 IP；刷新按钮强制拉新。
- **传文件**：Files 页选在线设备发送；接收默认自动落 Download，同名自动改名。

### 数据目录
`/data/adb/ts_ssh_gateway/`（`ssh/` 与 `ts/` 子目录，密钥文件权限 600）。
备份恢复时连同此目录一起备份；内含私钥，切勿外发。

## 回退

KernelSU 里停用本模块、重新启用旧的 shellscaled 与 ssh_gateway，重启即可。
旧数据目录 `/data/adb/shellscaled`、`/data/adb/ssh_gateway` 安装时未删除。

## 注意事项

- **与透明代理共存**：手机上若跑 BOX / mihomo 类透明代理，必须把尾网段
  `100.64.0.0/10` 与 `fd7a:115c:a1e0::/48` 排除出 TUN 并设直连，
  否则会出现「探活假连通、实际超时」。MagicDNS 与代理 DNS 不要抢同一端口；
  面板里 MagicDNS 标注了与 BOX DNS 冲突慎开。
- **官方 Tailscale SSH 在安卓端起不来**（用户解析走不通），所以本模块自写
  SSH 服务端，不要指望开 tailscaled 的 `--ssh` 替代它。
- 默认 `--accept-dns=false --netfilter-mode=off`；MagicDNS 本地解析助手未包含，
  尾网域名解析走系统 DNS，连接请用尾网 IP。
- 改端口 / 开局域网监听 / 关尾网前，先确认自己还有别的办法连上手机，
  避免把自己锁在外面。
- BFU（解锁前启动）在 post-fs-data 阶段拉起守护；是否真正解锁前可用，
  以你自己完整重启不解锁实测为准。

## 源码说明

- `source/module/ctl.sh`：面板后端控制脚本（状态、开关、日志、统计等）
- `source/module/service.sh` / `post-fs-data.sh`：守护与解锁前启动
- `source/module/customize.sh`：安装与旧数据迁移
- `source/module/webroot/index.html`：Web 面板（单文件）
- `source/src/sshgw-main.go`：SSH 服务端源码（Go，arm64 静态编译）
- tailscaled 为 Tailscale v1.106.7 安卓适配构建（BSD 许可，
  见 `source/module/licenses/tailscale-LICENSE`），二进制只在发布 zip 内，
  源码目录不重复放二进制。

## 署名

**Muse智造** —— 模块守护、面板、迁移逻辑与 SSH 服务端均为自写。
