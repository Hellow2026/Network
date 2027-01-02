# SSH TS Proxy v1.1-c

**Tailscale 尾网 + SSH 服务端合并模块**，一个 KernelSU 模块、一个 Web 面板
同时管理两件事，替代早期分开装的两个模块：anasfanani 的
[magisk-tailscaled](https://github.com/anasfanani/magisk-tailscaled)
（Tailscale 尾网）与 VD171 的
[VD-dropbear](https://github.com/VD171/VD-dropbear)（SSH 服务端）。
现行版 SSH 后端为 C supervisor + 打补丁的 Dropbear
（替代早期 Go 版 sshgw），tailscaled 可选 UPX 压缩以减小体积。
只装早期那两个模块也能配合通用转发使用，映射本体不受影响，
仅三处写死合集路径的尾网调用会降级（见通用转发说明「配合模块」）。

> 署名：**Muse智造**

## 引用上游（源码出处）

本模块引用了以下上游项目的源码，在其基础上打包/打补丁，
上游源码版权归原作者所有：

| 上游 | 作者/组织 | 引用了什么 | 链接 |
| --- | --- | --- | --- |
| Dropbear | Matt Johnston | SSH 服务端源码（2026.95），本仓库只放补丁与 `localoptions.h`，编译时拉取上游源码打补丁 | https://github.com/mkj/dropbear （官网 https://matt.ucc.asn.au/dropbear/dropbear.html ） |
| Tailscale | Tailscale Inc. | tailscaled 尾网客户端（安卓适配构建，BSD 许可，见 `source/module/licenses/`） | https://github.com/tailscale/tailscale |

## 目录内容

| 路径 | 说明 |
| --- | --- |
| `source/module/` | 模块源码：守护/控制脚本、Web 面板、安装/迁移脚本、许可证 |
| `source/src/` | C 源码：`src/sshgw.c`（supervisor）、`src/sftp-server.c`、Dropbear 补丁、`build.sh`、`C-CHANGES.md` |

## 功能要点

- tailscaled 守护、开机自启（BFU 阶段拉起）、面板开关尾网/看状态与 Serve 映射
- SSH：root 公钥登录优先（可选密码，只存盐哈希），默认端口 2222，
  默认只听本机 + 尾网地址；支持 shell/exec/PTY/SFTP/端口转发
- 主机密钥双格式同步（OpenSSH PEM 与 Dropbear 格式，指纹不变）
- 面板：Overview / Device / Files / Settings，敏感信息打码显示
- 数据目录 `/data/adb/ts_ssh_gateway/`，内含私钥，切勿外发

## 构建

`source/src/build.sh` 用 aarch64 musl 交叉工具链静态编译 supervisor、
sftp-server 与打补丁的 Dropbear/dropbearkey；tailscaled 为 Tailscale
安卓适配构建（BSD 许可，见 `source/module/licenses/`），二进制不收录于此。

## 注意事项

- 与透明代理共存时，把尾网段 `100.64.0.0/10` 排除出 TUN 并设直连。
- 官方 Tailscale SSH 在安卓端起不来，不要指望 `--ssh` 替代本模块。
- 建议只用公钥登录，不要把 SSH 端口暴露到公网。
- 改端口/关尾网前确认自己还有别的办法连上手机。
