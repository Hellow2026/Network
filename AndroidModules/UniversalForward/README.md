# 通用转发（Universal Forward）v1.0 / versionCode 40

安卓 root 模块：邮件转发、短信转发、定位转发、映射（TCP/UDP）转发
与 Reloc 定位改写，带单文件 Web 面板。现行面板为 rewrite4 版（按页隔离重写）。

> 署名：**Muse智造**

## 配合模块

- **尾网与 SSH**（映射部分的配合依赖）：通用转发四个功能区里，
  只有**映射转发**这一部分依靠尾网：手机上 Surge/Loon/圈X 等
  工具的 MCP/API 端口先映射到安卓，再经尾网暴露出去，在外也
  能远程连通；没有尾网时映射只能在局域网内用。尾网与 SSH
  两种装法都可以：装 **SSH-TS-Proxy 合集**一个模块（尾网+SSH
  一体，SSH 2222 还可远程部署排障），或分开装独立的
  **Tailscale 模块**（如 KyuubiRan 的
  [Shellscaled](https://github.com/KyuubiRan/Shellscaled)、
  anasfanani 的
  [magisk-tailscaled](https://github.com/anasfanani/magisk-tailscaled)）。
  本模块不依赖 SSH/Dropbear，SSH 只是远程维护用。映射本体
  （bin/net-mux、配置 /data/adb/universal_forward/mappings.conf）
  不依赖合集，两种装法转发都能用。尾网调用已改为自动发现
  （ts-find.sh）：按名单挨个找 tailscale（合集优先，其次
  Shellscaled、magisk-tailscaled、KernelSU-Tailscaled、tailmask
  与 PATH/通配路径），找到后须 status 验证能连上正在运行的
  daemon 才采用。**注意：Tailscale 模块只能装一种**——合集、
  Shellscaled、magisk-tailscaled 等任选其一，不要同时装多个，
  多个 tailscaled 同时跑会抢端口、抢状态，自动发现也可能
  连错实例；节点名解析、取尾网 IP 绑监听、
  面板设备/Serve 记录都走发现结果。找不到尾网时映射总开关
  保持可开，映射卡徽章与设备列表标「尾网未连接」变灰提示；
  此时节点名目标转不过去，字面 IP 的局域网映射仍可用。
- **邮件、短信、定位三个功能区不依赖合集**，装上本模块即可
  独立使用。Reloc 引擎在家可局域网直连，在外经尾网连是可选
  增强（选点页 8464 只听尾网，打开选点需要尾网）。
- WorkBuddy 网关、BOX 透明代理与本模块不依赖，只是同机共存
  （共存时尾网段与 tailscale.com 须直连）。

## 引用上游（源码出处）

本模块集成引用了以下上游项目的源码，上游源码版权归原作者所有：

| 上游 | 作者 | 引用了什么 | 链接 |
| --- | --- | --- | --- |
| Reloc2 | Reukix | 定位改写引擎（集成在本模块内，`source/bin-src/reloc2/`，Go 构建，AGPL-3.0） | https://github.com/Reukix/Reloc2 |
| mitmhub | Reukix | Reloc2 依赖的 MITM 框架 | https://github.com/Reukix/mitmhub |

## 目录内容

| 路径 | 说明 |
| --- | --- |
| `source/module/` | 模块源码：守护/控制脚本、Web 面板（webroot/index.html）、module.prop |
| `source/bin-src/` | 二进制源码：net-mux.c、rev-proxy.c、mail-tool.c、LocTool/CamTool.java、reloc2/（Go） |

二进制（bin/net-mux、rev-proxy、mail-tool、reloc2 与 dex）不收录于此；
C 组件静态编译后可 UPX 压缩，reloc2 为 Go 构建（AGPL-3.0，
见 `source/bin-src/reloc2/LICENSE`），dex 由 Java 源码编译。

## 功能要点

- 邮件：SMTP/IMAP 转发与新邮件提醒（mail-tool C 版）
- 短信：转发、暗号触发定位/响铃/拍照回传（LocTool/CamTool dex）
- 映射：net-mux 单进程合并原始 TCP+UDP 映射监听
- Reloc：拦截 Apple 网络定位域名并改写坐标（代理口 8463 绑
  0.0.0.0，局域网+尾网可达；选点页 8464 仅尾网监听；
  无 token 鉴权，勿暴露到不可信网络）。测速：已知测速域名/路径
  （如 generate_204、captive）经引擎时本地直接回成功
  （204 / 200 Success），CONNECT 测速域名 80 端口内层同样
  本地回 204，均不出外网，测的是手机到安卓引擎这一段；
  443 与非测速域名仍 403。入口侧可用 fallback 组
  局域网优先、尾网兜底（test-url 用 http）
- 面板：映射/短信/邮件/定位/历史多页，玻璃/MD/自动主题与日夜模式
- 状态数据在 `/data/adb/universal_forward/`，含账号与历史，勿外发；
  本仓库不含任何 state、账号、密钥或个人配置

## 注意事项

- 与透明代理共存时，尾网段与 tailscale.com 须直连。
- 覆盖运行中的二进制会报 Text file busy：先停进程或原子替换。
- 刷入/覆盖前备份原模块与 state，确认回退办法。

## 使用说明

1. **安装**：KernelSU / Magisk 类环境刷入模块 zip，重启后在模块列表
   打开「通用转发」面板。刷入前备份原模块与
   `/data/adb/universal_forward/` 数据目录。
2. **映射转发**：面板「映射」页新增映射，填监听端口与目标地址端口，
   保存后自动监听；主页只显示在线映射。常用映射示例：Surge、Loon、
   Quantumult X 等工具的 MCP/API 端口转发到尾网。
3. **邮件转发**：面板「邮件」页填自己的 SMTP/IMAP 账号（用授权码，
   不要用登录密码），开启后新邮件转发到目标邮箱并提醒。
4. **短信转发**：面板「短信」页开启转发并填目标；暗号短信可触发
   定位/响铃/拍照回传，暗号在面板里自定义，不要用默认暗号。
5. **定位转发**：面板「定位」页开启后按间隔回传坐标、电量与地图链接；
   低电量自动回传可在面板开关。
6. **Reloc 定位改写**：引擎随模块启动，代理口 8463
   （局域网+尾网）、选点页 8464（只听尾网）。浏览器打开选点页选坐标保存；iPhone 端装本仓库
   `Reloc/` 下对应工具的定位改写插件并把策略指向引擎节点，
   改写成功后再开启防回弹插件；重新定位时先关防回弹。
7. **备份**：面板「备份」只保留最近一份；换机/重刷前先导出备份，
   数据目录含账号与历史记录，不要外发。
8. **排障**：覆盖运行中的二进制会报 Text file busy，先停进程或
   原子替换；与透明代理共存时尾网段与 tailscale.com 须直连；
   改映射/开关后主页状态不更新时，退出面板重进再看。

![通用转发功能区](images/zones.png)

### Reloc 使用方法（详细）

1. **引擎**：Reloc2 引擎集成在本模块内随模块启动，代理口 8463
   （局域网+尾网可达）、选点页 8464（只听尾网）。无 token 鉴权，
   不要把 8463/8464 暴露到不可信网络/公网。
2. **选点**：浏览器打开选点页 `http://<安卓尾网地址>:8464`，
   在地图上选坐标保存，收藏上限 50 个；保存后引擎即按新坐标改写。
3. **iPhone 端**：装本仓库 `Reloc/` 下对应工具（Loon/Surge/小火箭/
   Stash/圈X）的定位改写插件，策略指向能连到引擎 8463 的节点/组
   （在家局域网直连、在外经 Tailscale 尾网，可用 fallback 组
   局域网优先、尾网兜底）。插件顺序：防回弹在前、定位改写在后；
   本地规则不要压住五定位域名。

   各代理应用的 Reloc 模块直链（复制链接到对应应用里订阅/安装）：

   | 应用 | 定位改写 | 防回弹 |
   | --- | --- | --- |
| Loon | [Loon-Reloc定位改写.plugin](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Loon-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.plugin) | [Loon-Reloc防回弹.plugin](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Loon-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.plugin) |
| Surge | [Surge-Reloc定位改写.sgmodule](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.sgmodule) | [Surge-Reloc防回弹.sgmodule](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.sgmodule) |
| 小火箭 Shadowrocket | [Shadowrocket-Reloc定位改写.module](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Shadowrocket-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.module) | [Shadowrocket-Reloc防回弹.module](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Shadowrocket-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.module) |
| Stash | [Stash-Reloc定位改写.stoverride](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Stash-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.stoverride) | [Stash-Reloc防回弹.stoverride](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Stash-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.stoverride) |
| 圈X Quantumult X | [QuantumultX-Reloc定位改写.list](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/QuantumultX-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.list) | [QuantumultX-Reloc防回弹.list](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/QuantumultX-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.list) |
   | Surge 面板脚本 | [Surge-Reloc面板.js](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E9%9D%A2%E6%9D%BF.js) | — |
4. **生效与防回弹**：分享/刷新定位，位置变成选点坐标即改写成功；
   成功后再开启防回弹插件（两 gs-loc 域名 REJECT）防跳回真实位置。
5. **重新定位**：先关防回弹，再回选点页换坐标保存，分享定位确认
   生效后重新开启防回弹。顺序反了会改不动。
6. **测速**：策略组测速走引擎时，已知测速域名/路径（如
   generate_204）由引擎本地直接回成功、不出外网，测的是手机到
   安卓引擎这一段；测速失败先查引擎在不在听 8463。
7. **注意**：只改 Wi-Fi/基站网络定位，不改 GPS；防回弹挡不住
   GPS 融合拉回，户外强 GPS 时仍可能跳回。改插件/策略组后复查
   五域名实际命中规则，本地规则压住插件会让改写静默失效。

## 面板截图

| 主页 | 映射 | 短信 | 邮件 | 定位 |
| --- | --- | --- | --- | --- |
| ![主页](images/panel-home.svg) | ![映射](images/panel-fw.svg) | ![短信](images/panel-sms.svg) | ![邮件](images/panel-mail.svg) | ![定位](images/panel-loc.svg) |

