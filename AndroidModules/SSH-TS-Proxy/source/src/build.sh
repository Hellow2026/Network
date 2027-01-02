#!/bin/bash
# Build the C sshgw candidate: supervisor + patched Dropbear + sftp-server.
# Usage: ./build.sh [aarch64|host]   (default aarch64)
# aarch64: static musl, output out-aarch64/. The musl.cc cross gcc is a
#          32-bit x86 binary that cannot run in this VM, so compile with
#          clang/lld against the musl sysroot from the same tarball.
# host:    system gcc, for local functional tests, output out-host/
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
TARGET="${1:-aarch64}"
DB_VER="2026.95"
WORK="work-$TARGET"
OUT="out-$TARGET"

rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"
tar xjf "dl/dropbear-$DB_VER.tar.bz2" -C "$WORK"
cd "$WORK/dropbear-$DB_VER"
patch -p1 < "../../patches/dropbear-$DB_VER-sshgw.patch" >/dev/null
cp ../../localoptions.h .

CONF_OPTS="--disable-zlib --disable-syslog --disable-shadow
  --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmp
  --disable-wtmpx --disable-loginfunc --disable-pututline --disable-pututxline
  --enable-bundled-libtom"
if [ "$TARGET" = "aarch64" ]; then
  if [ ! -d "$ROOT/aarch64-linux-musl-cross" ]; then
    echo "musl cross toolchain missing, extracting..." >&2
    tar xzf "$ROOT/dl/aarch64-linux-musl-cross.tgz" -C "$ROOT"
  fi
  SYSROOT="$ROOT/aarch64-linux-musl-cross/aarch64-linux-musl"
  GCCLIB=$(echo "$ROOT"/aarch64-linux-musl-cross/lib/gcc/aarch64-linux-musl/*)
  mkdir -p "$ROOT/$WORK/tools"
  cat > "$ROOT/$WORK/tools/aarch64-cc" <<EOF
#!/bin/sh
exec clang --target=aarch64-linux-musl --sysroot="$SYSROOT" \\
  -B"$GCCLIB" -L"$GCCLIB" -fuse-ld=lld "\$@"
EOF
  cat > "$ROOT/$WORK/tools/aarch64-ranlib" <<'EOF'
#!/bin/sh
exec llvm-ar s "$@"
EOF
  chmod +x "$ROOT/$WORK/tools/aarch64-cc" "$ROOT/$WORK/tools/aarch64-ranlib"
  CC="$ROOT/$WORK/tools/aarch64-cc" AR="llvm-ar" \
  RANLIB="$ROOT/$WORK/tools/aarch64-ranlib" \
  CFLAGS="-Os -ffunction-sections -fdata-sections" \
  LDFLAGS="-Wl,--gc-sections -Wl,-s" \
  ./configure --host=aarch64-linux-musl --enable-static $CONF_OPTS >/dev/null
else
  CFLAGS="-Os" ./configure $CONF_OPTS >/dev/null
fi
make -j"$(nproc)" PROGRAMS="dropbear dropbearkey" >/dev/null
cd "$ROOT"

if [ "$TARGET" = "aarch64" ]; then
  CC="$ROOT/$WORK/tools/aarch64-cc"; STATIC="-static -Wl,-s"
else
  CC="gcc"; STATIC=""
fi
$CC -Os -Wall -Wextra -ffunction-sections -fdata-sections $STATIC \
  -o "$OUT/sshgw.c-candidate" src/sshgw.c -Wl,--gc-sections
$CC -Os -Wall -Wextra -ffunction-sections -fdata-sections $STATIC \
  -o "$OUT/sftp-server" src/sftp-server.c -Wl,--gc-sections
cp "$WORK/dropbear-$DB_VER/dropbear" "$OUT/dropbear"
cp "$WORK/dropbear-$DB_VER/dropbearkey" "$OUT/dropbearkey"
if [ "$TARGET" != "aarch64" ]; then
  strip "$OUT/sshgw.c-candidate" "$OUT/sftp-server" "$OUT/dropbear" "$OUT/dropbearkey"
fi
chmod +x "$OUT"/*
echo "== $OUT =="
ls -lh "$OUT"
file "$OUT"/*
