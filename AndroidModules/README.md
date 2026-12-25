# Android Modules（安卓模块）

本文件夹存放为安卓 root 设备（KernelSU / Magisk 类环境）自制的模块，
每个模块一个子文件夹，内含详细说明、源码与编译好的刷入包。

> 署名：**Muse智造**

## 模块列表

| 模块 | 说明 | 版本 |
| --- | --- | --- |
| [SSH TS Proxy](SSH-TS-Proxy/) | Tailscale 尾网 + SSH 服务端合并模块，一个面板管两件事 | v1.0 |
| [WorkBuddy 网关](WorkBuddy-Gateway/) | 腾讯 CodeBuddy/WorkBuddy 账号转 OpenAI 兼容 API 的安卓网关，带小面板 | v1.0 |

## 约定

- 每个模块目录包含：`README.md`（详细说明与使用方法）、`source/`（源码）、
  编译好的模块 zip（可直接在 KernelSU / Magisk 里刷入）。
- 源码与发布包均已做敏感信息扫描，不含任何个人账号、密钥、节点地址等参数；
  使用时请填自己的账号与公钥。
- 刷入前请先备份原有模块与数据，确认回退办法后再重启。
