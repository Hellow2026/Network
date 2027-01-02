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
- Reloc：拦截 Apple 网络定位域名并改写坐标（8463/8464，
  仅尾网监听；无 token 鉴权，勿暴露到不可信网络）
- 面板：映射/短信/邮件/定位/历史多页，玻璃/MD/自动主题与日夜模式
- 状态数据在 `/data/adb/universal_forward/`，含账号与历史，勿外发；
  本仓库不含任何 state、账号、密钥或个人配置

## 注意事项

- 与透明代理共存时，尾网段与 tailscale.com 须直连。
- 覆盖运行中的二进制会报 Text file busy：先停进程或原子替换。
- 刷入/覆盖前备份原模块与 state，确认回退办法。
