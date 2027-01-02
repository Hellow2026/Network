# fix-v40 bin-src / bin 说明（2027-01-01）

## bin/ 产物
- `net-mux` 108,968 未压缩（UPX --best --lzma 可到 59,216，只省约 50KB，
  常驻监听进程不值得为此首次引入 UPX 启动面，评估后不压）
- `rev-proxy` 242,916 UPX（未压 570,192）；`mail-tool` 244,908 UPX（未压 578,096）；
  `reloc2` 2,067,464 UPX（未压 7,602,529）。UPX 5.3.1 --best --lzma，
  `upx -t` 过、解压往返 sha256 与未压版一致。
- `loc-tool.dex` 22,616 / `cam-tool.dex` 11,588：从 v40 包取的旧版。
  LocTool.java 已改 RECEIVER_NOT_EXPORTED，但 dex 未按新源码重编，
  bin 里仍是旧行为；重编后须真机验短信回执仍收到，防重复短信未真机验证。

## 构建
- C：surge-forward/build/aarch64-cc -Os -static -s -ffunction-sections
  -fdata-sections -Wl,--gc-sections（rev-proxy/mail-tool 链 mbedtls-arm 静态库）
- reloc2：GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags='-s -w'
  （GET/POST 无 token、白名单保留，与 v38/v36 行为口径一致）

## 对应性
- net-mux.c 由 work/bin-src/tcp-mux.c 同源改名：v40 部署 bin/tcp-mux 改名
  bin/net-mux，service.sh/spec（state/net-mux.spec）已是 net-mux 名；
  日志前缀/env（NET_MUX_*，旧 TCP_MUX_* 兼容）同步。
- reloc2/ 为 build-v33 完整源码（此前 bin-src 只有 main/page/server/settings
  + web，缺 reloc.go/attacker.go/clienthello.go/go.mod/测试等无法独立构建）。
- rev-proxy.go / mail-tool.go 为旧 Go 参考实现，未同步本次 C 修复
  （mail-tool.go 仅同步了 route-memory 路径一行）；出货以 .c 为准。
