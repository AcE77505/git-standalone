#!/system/bin/sh
# ============================================================================
# build-ndk.sh —— 用 Android NDK 直接编单文件静态 git（arm64 / bionic / API 29）
#
# 与 build.sh 的区别：
#   build.sh   要 aarch64 **Linux** 宿主 + musl-gcc（在手机上跑不了）
#   本脚本     用 NDK 的 clang + bionic sysroot，可以在 Android 设备上直接编
#
# 前置条件（都可用环境变量覆盖）：
#   NDK        NDK 目录，需含 toolchains/llvm/prebuilt/*/sysroot
#   NDKCC      编译器入口（默认取 NDK 自带 clang）
#   PERL       静态 perl（openssl 的 Configure 是 perl 脚本；默认取 PATH 里的 perl）
#   GLIBC_LIB  若 NDK 的 llvm 工具是 glibc 宿主版，指向其 glibc 运行时目录；
#              官方 NDK 的 x86_64 宿主工具链不需要，留空即可
#
# 产物：$OUT（单文件静态 git，约 27MB；strip 后约 9MB）
#
# 用法：
#   NDK=/path/to/android-ndk ./build-ndk.sh
# ============================================================================
set -e

: "${API:=29}"
: "${JOBS:=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
: "${WORK:=./work-ndk}"
: "${OUT:=$WORK/git}"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SRC=$WORK/src
BIN=$WORK/bin
P=$WORK/prefix
mkdir -p "$SRC" "$BIN" "$P"

NDK="${NDK:?请用 NDK=/path/to/android-ndk 指定 NDK 目录}"
PERL="${PERL:-$(command -v perl || true)}"
GLIBC_LIB="${GLIBC_LIB:-}"

PRE=$(ls -d "$NDK"/toolchains/llvm/prebuilt/*/ 2>/dev/null | head -1)
PRE=${PRE%/}
SYSROOT=$PRE/sysroot
[ -d "$SYSROOT" ] || { echo "找不到 sysroot：$SYSROOT" >&2; exit 1; }
[ -n "$PERL" ] || { echo "需要 perl（openssl 的 Configure 是 perl 脚本），可用 PERL= 指定" >&2; exit 1; }

NDKCC="${NDKCC:-$PRE/bin/clang}"
AR_BIN="${AR_BIN:-$PRE/bin/llvm-ar}"
LD_BIN="${LD_BIN:-$PRE/bin/ld.lld}"

# 工具链包装：autotools 需要带 triplet 前缀的名字；
# 工具是 glibc 宿主版时还要带上 glibc 运行时路径
wrap() { # 名字  实际命令
    cat > "$BIN/aarch64-linux-android-$1" <<EOF
#!/system/bin/sh
${GLIBC_LIB:+export LD_LIBRARY_PATH=$GLIBC_LIB:\$LD_LIBRARY_PATH}
exec $2 "\$@"
EOF
    chmod +x "$BIN/aarch64-linux-android-$1"
}
wrap cc "$NDKCC"
wrap gcc "$NDKCC"
wrap ld "$LD_BIN"
wrap ar "$AR_BIN"
wrap ranlib "$AR_BIN s"

# autoconf 的 ld 探测（$CC -print-prog-name=ld）只返回相对名 "ld"，
# 再按 PATH 找同名可执行文件，所以 PATH 里得有一个叫 ld 的
cp "$BIN/aarch64-linux-android-ld" "$BIN/ld"

# Android 没有独立 librt（相关功能已并入 libc），造个空 librt.a 应付 -lrt
( cd "$BIN" && "$BIN/aarch64-linux-android-ar" rcs librt.a ) 2>/dev/null || true

export PATH="$BIN:$P/bin:$PATH"
[ -n "$GLIBC_LIB" ] && export PATH="$GLIBC_LIB/../bin:$PATH"
export NDK_API=$API
export LD=$BIN/aarch64-linux-android-ld

dl() { # url  out
    [ -f "$2" ] && return 0
    echo "==> 下载 $1"
    curl -fsSL --max-time 600 -o "$2" "$1" || { echo "下载失败: $1"; exit 1; }
}

unpack() { # tarball  dirname
    [ -d "$SRC/$2" ] && return 0
    mkdir -p "$SRC/$2"
    tar xf "$SRC/$1" -C "$SRC/$2" --strip-components=1 2>/dev/null && return 0
    mkdir -p "$SRC/_x"
    tar xf "$SRC/$1" -C "$SRC/_x"
    mv "$SRC/_x"/* "$SRC/$2"/ 2>/dev/null || true
    rm -rf "$SRC/_x"
}

echo "==================== 1. 下载源码 ===================="
# kernel.org / openssl.org 在国内经常超时，优先用 GitHub tarball
dl "https://api.github.com/repos/openssl/openssl/tarball/openssl-3.0.13" "$SRC/openssl.tar.gz"
dl "https://curl.se/download/curl-8.6.0.tar.gz"                       "$SRC/curl.tar.gz"
dl "https://api.github.com/repos/c-ares/c-ares/tarball/cares-1_27_0"    "$SRC/cares.tar.gz"
dl "https://www.kernel.org/pub/software/scm/git/git-2.43.4.tar.xz"     "$SRC/git.tar.xz"

echo "==================== 2. openssl（静态） ===================="
unpack openssl.tar.gz openssl
( cd "$SRC/openssl"
  # 不用 android-arm64 目标 —— 它会按 meta/platforms.json 的最大 API 去找
  # aarch64-linux-android<max>-clang（有些 NDK 包里没有该 wrapper，且那些
  # wrapper 依赖 /usr/bin/env bash）。改用 linux-aarch64，工具链全显式给。
  rm -f Makefile configdata.pm
  CC=$BIN/aarch64-linux-android-cc \
  AR=$BIN/aarch64-linux-android-ar \
  RANLIB=$BIN/aarch64-linux-android-ranlib \
  "$PERL" ./Configure linux-aarch64 \
      --prefix="$P/openssl" --openssldir="$P/openssl/ssl" \
      --cross-compile-prefix= \
      no-shared no-module no-tests no-legacy \
      CFLAGS="-O2 -fPIC -D__ANDROID_API__=$API" \
      "LDFLAGS=-static --sysroot=$SYSROOT" >/dev/null
  make -j"$JOBS" build_sw >/dev/null 2>&1
  make install_sw >/dev/null 2>&1 )

echo "==================== 3. c-ares（DNS 兜底） ===================="
unpack cares.tar.gz c-ares
( cd "$SRC/c-ares" && patch -p1 -s < "$SCRIPT_DIR/patches/c-ares-1.27.0-dns.patch" ) || true
# c-ares 的 GitHub tarball 不自带 configure，走它自带的 CMake 构建
cmake -S "$SRC/c-ares" -B "$WORK/cares-build" -G Ninja \
    -DCMAKE_C_COMPILER="$BIN/aarch64-linux-android-cc" \
    -DCMAKE_AR="$BIN/aarch64-linux-android-ar" \
    -DCMAKE_RANLIB="$BIN/aarch64-linux-android-ranlib" \
    -DCMAKE_INSTALL_PREFIX="$P/cares" \
    -DCMAKE_C_FLAGS="-O2 -fPIC -D__ANDROID_API__=$API" \
    -DCMAKE_EXE_LINKER_FLAGS="-static --sysroot=$SYSROOT" \
    -DBUILD_SHARED_LIBS=OFF -DCARES_STATIC=ON -DCARES_SHARED=OFF \
    -DCARES_BUILD_TESTS=OFF -DCARES_BUILD_TOOLS=OFF >/dev/null
cmake --build "$WORK/cares-build" --parallel "$JOBS" >/dev/null 2>&1
cmake --install "$WORK/cares-build" >/dev/null 2>&1

echo "==================== 4. curl（含 Android 系统证书补丁） ===================="
unpack curl.tar.gz curl
( cd "$SRC/curl" && patch -p1 -s < "$SCRIPT_DIR/patches/curl-8.6.0-android-ca.patch" )
( cd "$SRC/curl"
  CC=$BIN/aarch64-linux-android-cc \
  AR=$BIN/aarch64-linux-android-ar \
  RANLIB=$BIN/aarch64-linux-android-ranlib \
  ./configure \
    --host=aarch64-linux-android \
    --prefix="$P/curl" \
    --disable-shared --enable-static \
    --with-openssl="$P/openssl" \
    --with-zlib="$SYSROOT/usr" \
    --enable-ares="$P/cares" \
    --without-libidn2 --without-librtmp --without-brotli \
    --without-libssh2 --without-libssh --without-gssapi --without-libpsl \
    --without-nghttp2 --without-nghttp3 --without-zstd \
    --disable-ldap --disable-ldaps --disable-manual \
    --disable-dict --disable-telnet --disable-tftp --disable-pop3 \
    --disable-imap --disable-smtp --disable-gopher --disable-rtsp --disable-smb \
    --disable-mqtt --disable-alt-svc --disable-hsts \
    --disable-aws --disable-unix-sockets \
    CPPFLAGS="-I$P/openssl/include -I$P/cares/include" \
    LDFLAGS="-static --sysroot=$SYSROOT -L$P/openssl/lib -L$P/cares/lib -L$SYSROOT/usr/lib/aarch64-linux-android" \
    >/dev/null 2>&1
  make -j"$JOBS" -C lib LDFLAGS="-static" >/dev/null 2>&1 )

# 手动装 curl：`make install` 会卡在 docs/man 生成上
mkdir -p "$P/curl/lib" "$P/curl/include" "$P/curl/bin"
cp "$SRC/curl/lib/.libs/libcurl.a" "$P/curl/lib/"
cp -r "$SRC/curl/include/curl" "$P/curl/include/"
cat > "$P/curl/bin/curl-config" <<EOF
#!/system/bin/sh
prefix=$P/curl
case "\$1" in
  --version) echo "libcurl 8.6.0" ;;
  --vernum) echo "080600" ;;
  --features) echo "AsynchDNS HTTPS-proxy IPv6 Largefile NTLM SSL TLS-SRP libz threadsafe" ;;
  --protocols) echo "FILE FTP FTPS HTTP HTTPS IPFS IPNS" ;;
  --libs|--static-libs) echo "-L\$prefix/lib -lcurl -lcares -lssl -lcrypto -lz -ldl" ;;
  --cflags) echo "-DCURL_STATICLIB -I\$prefix/include" ;;
  *) echo "unknown option: \$1" >&2; exit 1 ;;
esac
EOF
chmod +x "$P/curl/bin/curl-config"

echo "==================== 5. git（单文件） ===================="
unpack git.tar.xz git
( cd "$SRC/git" && patch -p1 -s < "$SCRIPT_DIR/patches/git-2.43.4-android.patch" )
( cd "$SRC/git" && patch -p1 -s < "$SCRIPT_DIR/patches/git-2.43.4-bionic.patch" )

( cd "$SRC/git"
  CC=$BIN/aarch64-linux-android-cc \
  AR=$BIN/aarch64-linux-android-ar \
  RANLIB=$BIN/aarch64-linux-android-ranlib \
  ./configure \
    --host=aarch64-linux-android \
    --prefix="$P/git-install" \
    --with-curl="$P/curl" \
    --with-openssl="$P/openssl" \
    --with-zlib="$SYSROOT/usr" \
    --without-expat --without-libpcre --without-libpcre2 \
    --without-tcltk --without-python --without-iconv \
    CPPFLAGS="-I$P/curl/include -I$P/cares/include -I$P/openssl/include -D__ANDROID_API__=$API" \
    LDFLAGS="-static --sysroot=$SYSROOT -L$P/curl/lib -L$P/cares/lib -L$P/openssl/lib -L$BIN -L$SYSROOT/usr/lib/aarch64-linux-android" \
    LIBS="-lcurl -lcares -lssl -lcrypto -lz -ldl" >/dev/null
  make -j"$JOBS" \
    RUNTIME_PREFIX=YesPlease \
    PROCFS_EXECUTABLE_PATH=/proc/self/exe \
    gitexecdir=libexec/git-core \
    template_dir=share/git-core/templates >/dev/null 2>&1 )

mkdir -p "$(dirname "$OUT")"
cp "$SRC/git/git" "$OUT"
chmod +x "$OUT"

echo "====================================================="
echo "构建完成：$OUT"
ls -lh "$OUT" | awk '{print "  体积：" $5}'
echo "用法：cp $OUT /你的路径/git && cd /你的路径 && ./git ..."
echo "注意：单文件必须叫 git（或任何不以 git- 开头的名字）"
echo "====================================================="
