# Reloc 定位改写 / 防回弹

Loon、Surge、小火箭、Stash、Quantumult X 五种工具各两版：
定位改写（五域名指向 Reloc 引擎）与防回弹（两 gs-loc 域名 REJECT）。
定位改写成功后开启防回弹；重新定位时先关闭防回弹。

> 署名：**Muse智造**

## 引用上游（源码出处）

本目录的插件/模块是配合以下上游项目使用的，上游源码版权归原作者所有：

| 上游 | 作者 | 引用了什么 | 链接 |
| --- | --- | --- | --- |
| Reloc2 | Reukix | 定位改写引擎本体（MITM 改写网络定位），本目录插件只负责把五域名流量指向引擎；策略组图标亦引用作者仓库的小猫图 | https://github.com/Reukix/Reloc2 |
| mitmhub | Reukix | Reloc2 依赖的 MITM 框架 | https://github.com/Reukix/mitmhub |

引擎本体不在本仓库内，需自行从上游仓库获取源码编译部署。
