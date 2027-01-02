# WorkBuddy 网关（KernelSU 模块）v1.0

把腾讯 CodeBuddy / WorkBuddy 账号变成 OpenAI 兼容 API 的安卓网关模块，
带 MD 风格小面板。现行版套用官方上游 v2026.12.28.1626 本体
（`bin/wb2api`，可 UPX 压缩），模块层负责守护、转发与面板。

> 署名：**Muse智造**

## 引用上游（源码出处）

本模块引用了以下上游项目，上游源码版权归原作者所有：

| 上游 | 作者 | 引用了什么 | 链接 |
| --- | --- | --- | --- |
| workbuddy2api-panel | misakano7545 | 网关程序本体（官方 linux-arm64 二进制套进模块 `bin/wb2api`，二进制不收录于此） | https://github.com/misakano7545/workbuddy2api-panel |

## 目录内容

- `source/module/`：守护/控制脚本（ctl.sh、service.sh、fwd.sh、
  action.sh、customize.sh）、Web 面板（webroot/index.html）、module.prop。
- 网关程序本体为上游 workbuddy2api-panel，二进制不收录于此；
  打包时把上游 linux-arm64 二进制放进模块 `bin/wb2api`。

## 功能要点

- 默认端口 7863，只听回环并转发到本机尾网地址，不暴露局域网
- 面板：自启/网关开关、重启、运行时长、api_key 显示/复制/更改、
  地址/端口修改、日志分类查看、日夜主题
- 入站支持 /v1/chat/completions、/v1/responses、/v1/messages；
  模型名带 cn: / global: 前缀区分账号区与积分
- 首次运行自动生成随机 api_key；数据在 `/data/adb/workbuddy_gateway/`，
  更新模块不丢账号凭证，备份该目录等于备份账号，勿外发
- 客户端地址示例：`https://<你的尾网域名>/wb/v1`（需 Tailscale Serve
  把 /wb 转到 127.0.0.1:7863）或 `http://<尾网IP>:7863/v1`

## 风险声明

非官方反代方案，依赖上游项目，账号有风控/封禁风险，无 SLA。
主力账号慎用，后果自负。
