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

## 使用方法（Reloc2）

1. **引擎**：Reloc2 引擎跑在安卓通用转发模块里（或按上游仓库自行
   编译部署），代理口 8463、选点页 8464，只听尾网/局域网，
   不要暴露到公网（无 token 鉴权）。
2. **选点**：浏览器打开选点页 `http://<引擎地址>:8464`，在地图上
   选坐标保存；收藏上限 50 个。保存后引擎即按新坐标改写。
3. **iPhone 端**：装本目录对应工具的定位改写插件（Loon/Surge/
   小火箭/Stash/圈X 各一版），策略指向能连到引擎 8463 的节点/组
   （局域网直连或经 Tailscale 尾网）。插件顺序：防回弹在前、
   定位改写在后；本地规则不要压住五域名。
4. **生效**：分享/刷新定位，位置变成选点坐标即改写成功；
   成功后开启防回弹插件（两 gs-loc 域名 REJECT），防止跳回真实位置。
5. **重新定位**：先关防回弹，再回选点页换坐标保存，分享定位确认
   生效后重新开启防回弹。顺序反了会改不动。
6. **注意**：只改 Wi-Fi/基站网络定位，不改 GPS；防回弹挡不住
   GPS 融合拉回，户外强 GPS 时仍可能跳回。改插件/策略组后
   复查五域名实际命中规则，本地规则压住插件会让改写静默失效。

## 脚本/插件直链（引用链接）

- [Loon-Reloc定位改写.plugin](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Loon-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.plugin)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Loon-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.plugin`
- [Loon-Reloc防回弹.plugin](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Loon-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.plugin)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Loon-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.plugin`
- [Surge-Reloc定位改写.sgmodule](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.sgmodule)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.sgmodule`
- [Surge-Reloc防回弹.sgmodule](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.sgmodule)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.sgmodule`
- [Surge-Reloc面板.js](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E9%9D%A2%E6%9D%BF.js)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Surge-Reloc%E9%9D%A2%E6%9D%BF.js`
- [Shadowrocket-Reloc定位改写.module](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Shadowrocket-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.module)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Shadowrocket-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.module`
- [Shadowrocket-Reloc防回弹.module](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Shadowrocket-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.module)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Shadowrocket-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.module`
- [Stash-Reloc定位改写.stoverride](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Stash-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.stoverride)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Stash-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.stoverride`
- [Stash-Reloc防回弹.stoverride](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Stash-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.stoverride)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/Stash-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.stoverride`
- [QuantumultX-Reloc定位改写.list](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/QuantumultX-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.list)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/QuantumultX-Reloc%E5%AE%9A%E4%BD%8D%E6%94%B9%E5%86%99.list`
- [QuantumultX-Reloc防回弹.list](https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/QuantumultX-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.list)
  `https://raw.githubusercontent.com/Hellow2026/Network/main/Reloc/QuantumultX-Reloc%E9%98%B2%E5%9B%9E%E5%BC%B9.list`

![Reloc2 定位改写流程](images/reloc-flow.png)
