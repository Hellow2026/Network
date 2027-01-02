# Android Modules（安卓模块）

本文件夹存放为安卓 root 设备（KernelSU / Magisk 类环境）自制的模块，
每个模块一个子文件夹，内含详细说明与源码。

> 署名：**Muse智造**

## 模块列表

| 模块 | 说明 | 版本 |
| --- | --- | --- |
| [SSH TS Proxy](SSH-TS-Proxy/) | Tailscale 尾网 + SSH 服务端合并模块（C supervisor + Dropbear） | v1.1-c |
| [WorkBuddy 网关](WorkBuddy-Gateway/) | 腾讯 CodeBuddy/WorkBuddy 账号转 OpenAI 兼容 API 的安卓网关，带小面板 | v1.0（上游 v2026.12.28.1626） |
| [通用转发](UniversalForward/) | 邮件/短信/定位/映射转发与 Reloc 定位改写，带 Web 面板 | v1.0 / versionCode 40（try27 面板） |

## 约定

- 每个模块目录包含：`README.md`（详细说明与使用方法）、`source/`（源码）。
  二进制与刷入包不重复收录进源码目录，构建方式见各模块 README。
- 源码已做敏感信息扫描，不含任何个人账号、密钥、节点地址等参数；
  使用时请填自己的账号与公钥。
- 刷入前请先备份原有模块与数据，确认回退办法后再重启。
