# sshgw C 版打包说明（2026-12-27）

基线：当前 Go 版整包 TS-SSH-Gateway-Go-current-20261227.zip
（ctl.sh/service.sh/customize.sh/post-fs-data.sh/index.html 与单独发来的
文件哈希一致），旧 C 参考 sshgw.c/sftp-server.c/Dropbear 2026.95 补丁/
localoptions.h/build.sh。

## 包内改动（相对 Go 版整包）
- bin/sshgw 换 C supervisor（98,200 字节，静态 musl aarch64，stripped）
- 新增 bin/dropbear（326,792）、bin/dropbearkey（162,256）、
  bin/sftp-server（66,728），同上静态 musl aarch64
- customize.sh：三个新二进制加 set_perm 0755；host_key.db chmod 600
- module.prop：version v1.1-c，versionCode 3
- 新增 licenses/dropbear-LICENSE
- ctl.sh/service.sh/post-fs-data.sh/webroot/index.html/action.sh/
  bin/tailscale/bin/tailscaled 原样保留（哈希未变）

## 检查中发现并修的错误（相对旧 C 参考）
1. KSU freezer：ctl 只迁 supervisor，dropbear 可能在迁移前 fork 而留在
   KSU 应用 cgroup，切后台被冻结（面板假绿、连接断）。supervisor 现在
   周期性把自己、dropbear 监听和其会话子孙迁回根 cgroup。
2. 停止不停会话：dropbear 会话子进程各自 setsid，旧版 kill 监听进程
   后已登录会话仍在。supervisor 最终停止时先收集子孙再一并终止；
   监听地址变化重启时则保留已有会话（同 Go 版 unlisten，不断连），
   并保留旧日志管道继续收日志。
3. 日志合成：补 auth ok pubkey/password/keyboard 与 login root 行
   （ctl 统计/最近登录解析）；去掉 Bad password/不存在用户的重复
   auth fail 合成（ctl 已匹配原生行，旧版会双计数）；pubkey 坏签名
   补 auth fail pubkey。keyboard-interactive 成功日志与 password
   区分。
4. 主机密钥：host_key 存在但不可解析/非 ed25519 时拒绝启动，
   即使 host_key.db 有效也不静默换身份。
5. 端口解析严格化（非数字/超范围回退 2222，只许 1024–65535）；
   keys 计数、checkkey 字段数上限 64、base64 长度 %4==1 等小修。
6. SFTP：畸形包 path=NULL 时 stat/unlink/mkdir/rename/symlink 等
   空指针崩溃补守卫；readdir 的 lstat errno 不再把 EOF 误报错误；
   write 偏移溢出检查。
7. Dropbear 补丁：password_enabled/password_hash 前导空白也 trim
   （同 Go TrimSpace）；env 变量名限标识符（addnewvar 安全）；
   localoptions 显式关 X11 转发。

## 验证（本地，未上真机）
- build.sh host + aarch64 均编译通过；aarch64 重编哈希一致（可复现）
- host 功能测试 28/28：子命令、指纹与 OpenSSH host_key 一致、
  host_key<->host_key.db 双向迁移指纹不变、不可解析 host_key 拒绝、
  ed25519/rsa 公钥、非 root/未授权拒绝、env、pty、退出码、
  password/keyboard-interactive、错密码拒绝、密码开关即时生效、
  SFTP 3MB 往返+mkdir+rename、scp、-L 转发、-R 拒绝、
  agent 转发不提供、改端口重监听且已有会话存活、
  supervisor 停止结束会话、只听 127.0.0.1（bind_all=0）
- 脚本 sh -n/bash -n 全过；ASAN/UBSAN 跑 helper 与畸形 SFTP 包无报错
- 四个二进制均为静态 musl aarch64、无解释器、GNU_STACK RW（不可执行）

## 未验证（需真机）
- 安卓真机 SELinux exec、devpts、尾网地址监听、KSU freezer 实测、
  BFU 解锁前启动、面板 RSS/假绿灯、真实客户端兼容、断连复现对比。
  回退：装回 Go 版备份包即可，host_key/authorized_keys/
  password_hash 格式未变，指纹不变；多出的 host_key.db 无害。
