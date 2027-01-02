# 通用转发（Universal Forward）v1.0 / versionCode 40

安卓 root 模块：邮件转发、短信转发、定位转发、映射（TCP/UDP）转发
与 Reloc 定位改写，带单文件 Web 面板。现行面板为 try27 版
（老 CSS 层逐批清理后的版本，JS 未动）。

> 署名：**Muse智造**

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
