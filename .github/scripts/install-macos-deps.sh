#!/usr/bin/env bash
#
# install-macos-deps.sh — macOS 门禁腿与发行腿的构建依赖单一来源
#
# 取证（2026-12-10，Build & Test run 48518064321 的 macos-build 原始日志）：
# macos-15-intel 属 Homebrew Tier 3——x86_64 macOS 没有任何 bottle
# （formulae.brew.sh 逐条核实：cmake / sqlite / curl / openssl@3 / zstd
# 只发布 x86_64_linux 与 arm 标签）。brew 在 API 模式下按上游 HEAD 解析
# 依赖图，镜像里已装的 formula 一律被判 outdated 而升级，整条链
# （curl→openssl@4、libmicrohttpd→gnutls→python@3.15、
#   libwebsockets→sphinx-doc）全部落到源码编译；该步 78 分钟后终止于
# sphinx-doc 的 pip 构建，job 的 90 分钟上限成了唯一出口，门禁无从出结论。
# 同一棵树在 Linux 腿只用 22 分钟。
#
# 处置：依赖供给不再经过 brew 的依赖求解器。base 工具链与基础 keg
# （cmake / ninja / pkgconf / sqlite / curl / zstd / openssl@3）只断言存在，
# 不升级、不递归安装；产品直接依赖（cJSON / libmicrohttpd / nghttp2 /
# libwebsockets）按 Linux 发行腿 lib-builddeps.sh 的同源版本与同源参数
# 自编译，装入 brew prefix。于是：两腿依赖集合与版本对齐 Linux、
# Tier 3 的源码编译不再由上游 API 漂移决定、失败点收敛在本脚本内。
#
# 版本口径（与 Ubuntu 24.04 门禁腿一致）：cJSON 1.7.18、libmicrohttpd
# 1.0.1、nghttp2 1.59.0、libwebsockets 4.3.3。libevent 不装：源码内无
# 任何 AIRY_HAS_LIBEVENT 分支（仅 CMake 变量），装上也不参与产品行为。
#
# 安装前缀收口到独立目录 ${AIRY_MACOS_DEPS_PREFIX:-$HOME/airy-macos-deps}，
# 不再写 brew prefix：该目录只含本脚本自编译的四件，workflow 以
# actions/cache 整体缓存（key 含本脚本哈希，版本或参数一改即自动失效）。
# 冷跑自编译一次，热跑按产物存在性直接跳过；同时不再受 runner 镜像
# 预装了哪几个库的影响（此前镜像自带 libnghttp2，会与自编译面混用）。
#
# 用法: install-macos-deps.sh
# 输出: 追加 PKG_CONFIG_PATH / CFLAGS / LDFLAGS / CMAKE_PREFIX_PATH /
#       OPENSSL_ROOT_DIR / AIRY_DEPS_PREFIX 到 $GITHUB_ENV，
#       后续 Configure 步骤直接继承，无需再写 brew --prefix 字面量。

set -euo pipefail

CJSON_VER=1.7.18
MHD_VER=1.0.1
NGHTTP2_VER=1.59.0
LWS_VER=4.3.3

[ "$(uname -s)" = "Darwin" ] || { echo "::error::[macos-deps] 仅用于 macOS runner"; exit 1; }
command -v brew >/dev/null 2>&1 || { echo "::error::[macos-deps] runner 上没有 brew"; exit 1; }

BREW_PREFIX="$(brew --prefix)"
PREFIX="${AIRY_MACOS_DEPS_PREFIX:-$HOME/airy-macos-deps}"
JOBS="$(sysctl -n hw.ncpu)"
WORK="$(mktemp -d /tmp/airy-macos-deps.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

log() { printf '[macos-deps] %s\n' "$*"; }
die() { printf '::error::[macos-deps] %s\n' "$*"; exit 1; }

mkdir -p "$PREFIX/lib" "$PREFIX/include"

# 基础 keg 只断言不升级。镜像变更导致缺件时，此处的错误即修复指令；
# 绝不以「顺手 brew install」把结论交给一次 40 分钟的源码编译。
# 判据用 opt 链接是否存在（brew 拓扑下 keg 已安装即有 opt 项），
# 不再为每个 formula 起一次 brew（11 次调用约占 9s 且随 brew 版本漂移）。
require_keg() {
  [ -e "$BREW_PREFIX/opt/$1" ] \
    || die "base keg '$1' 不在镜像内（Homebrew Tier 3 无 bottle；请评估镜像基线）"
}

for f in cmake ninja pkgconf sqlite curl zstd openssl@3; do
  require_keg "$f"
done

OSSL="$BREW_PREFIX/opt/openssl@3"
SQLITE="$BREW_PREFIX/opt/sqlite"
CURL_P="$BREW_PREFIX/opt/curl"
ZSTD="$BREW_PREFIX/opt/zstd"
ZLIB=""
if [ -e "$BREW_PREFIX/opt/zlib" ]; then
  ZLIB="$BREW_PREFIX/opt/zlib"
fi

[ -f "$OSSL/include/openssl/ssl.h" ] \
  || die "openssl@3 头文件缺失：$OSSL/include/openssl/ssl.h"

# 多镜像取料：用法 fetch <输出> <URL...>。
# 单个上游镜像抖动（GNU ftp 曾整体不可达，run 48932585055 的 macOS 腿即因此
# 判红）不应把整条腿判成红：mirror 列表内内容同版本同包，逐个尝试，全部失败
# 才报错。成功的那个 URL 打进日志，取料来源可追溯——否则「从哪来的」只能靠猜。
fetch() {
  local out="$1" url
  shift
  for url in "$@"; do
    if curl -fsSL --retry 3 --retry-delay 5 -o "$out" "$url"; then
      log "取料成功：$url"
      return 0
    fi
  done
  die "下载失败（镜像全部不可用）：$*"
}

# ── cJSON 1.7.18（与 Linux 发行腿同版本、同参数）──────────────────────
build_cjson() {
  if [ -e "$PREFIX/lib/libcjson.dylib" ]; then
    log "cJSON 已就位（跳过）"
    return 0
  fi
  log "自编译 cJSON ${CJSON_VER}"
  fetch "$WORK/cjson.tgz" \
    "https://github.com/DaveGamble/cJSON/archive/refs/tags/v${CJSON_VER}.tar.gz"
  tar -xzf "$WORK/cjson.tgz" -C "$WORK"
  local src
  src="$(ls -d "$WORK"/cJSON-* | head -1)"
  cmake -S "$src" -B "$WORK/cjson-b" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_INSTALL_NAME_DIR="$PREFIX/lib" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DENABLE_CJSON_TEST=OFF -DBUILD_SHARED_LIBS=ON >/dev/null
  cmake --build "$WORK/cjson-b" --parallel "$JOBS" >/dev/null
  cmake --install "$WORK/cjson-b" >/dev/null
}

# ── libmicrohttpd 1.0.1（Ubuntu 24.04 门禁腿同版本）──────────────────
# TLS 由 configure 自动探测：镜像有 gnutls 即编入（与 Linux 一致），
# 没有则以明文构建——产品代码没有任何 MHD TLS 选项（全仓无
# MHD_OPTION_HTTPS* 引用），此处不做取舍，跟随环境。
build_mhd() {
  if [ -e "$PREFIX/lib/libmicrohttpd.dylib" ]; then
    log "libmicrohttpd 已就位（跳过）"
    return 0
  fi
  log "自编译 libmicrohttpd ${MHD_VER}"
  fetch "$WORK/mhd.tgz" \
    "https://ftp.gnu.org/gnu/libmicrohttpd/libmicrohttpd-${MHD_VER}.tar.gz" \
    "https://ftpmirror.gnu.org/libmicrohttpd/libmicrohttpd-${MHD_VER}.tar.gz" \
    "https://mirrors.kernel.org/gnu/libmicrohttpd/libmicrohttpd-${MHD_VER}.tar.gz"
  tar -xzf "$WORK/mhd.tgz" -C "$WORK"
  local src
  src="$(ls -d "$WORK"/libmicrohttpd-* | head -1)"
  (
    cd "$src"
    ./configure --prefix="$PREFIX" --disable-doc --disable-examples \
      --disable-curl >/dev/null
    make -j"$JOBS" >/dev/null
    make install >/dev/null
  )
  if otool -L "$PREFIX/lib/libmicrohttpd.dylib" | grep -q gnutls; then
    log "libmicrohttpd 已编入 gnutls（与 Linux 腿一致）"
  else
    log "libmicrohttpd 以明文构建（镜像无 gnutls；产品未使用 MHD TLS）"
  fi
}

# ── nghttp2 1.59.0（Ubuntu 24.04 门禁腿同版本，仅库）─────────────────
build_nghttp2() {
  if [ -e "$PREFIX/lib/libnghttp2.dylib" ]; then
    log "nghttp2 已就位（跳过）"
    return 0
  fi
  log "自编译 nghttp2 ${NGHTTP2_VER}"
  fetch "$WORK/nghttp2.tgz" \
    "https://github.com/nghttp2/nghttp2/releases/download/v${NGHTTP2_VER}/nghttp2-${NGHTTP2_VER}.tar.gz"
  tar -xzf "$WORK/nghttp2.tgz" -C "$WORK"
  local src
  src="$(ls -d "$WORK"/nghttp2-* | head -1)"
  cmake -S "$src" -B "$WORK/nghttp2-b" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_INSTALL_NAME_DIR="$PREFIX/lib" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DENABLE_LIB_ONLY=ON -DENABLE_STATIC_LIB=OFF -DENABLE_SHARED_LIB=ON \
    -DENABLE_APP=OFF -DENABLE_EXAMPLES=OFF -DENABLE_HPACK_TOOLS=OFF \
    -DENABLE_PYTHON_BINDINGS=OFF -DENABLE_FAILURE_TESTS=OFF -DENABLE_DOC=OFF \
    >/dev/null
  cmake --build "$WORK/nghttp2-b" --parallel "$JOBS" >/dev/null
  cmake --install "$WORK/nghttp2-b" >/dev/null
}

# ── libwebsockets 4.3.3（与 Linux 发行腿逐参数一致）──────────────────
# 不走 brew formula：Tier 3 上该 formula 的构建链会拉 sphinx-doc 等
# 纯文档工具并源码编译，是 2026-12-10 门禁判红的直接失败点。
build_lws() {
  if [ -e "$PREFIX/lib/libwebsockets.dylib" ]; then
    log "libwebsockets 已就位（跳过）"
    return 0
  fi
  log "自编译 libwebsockets ${LWS_VER}"
  fetch "$WORK/lws.tgz" \
    "https://github.com/warmcat/libwebsockets/archive/refs/tags/v${LWS_VER}.tar.gz"
  tar -xzf "$WORK/lws.tgz" -C "$WORK"
  local src
  src="$(ls -d "$WORK"/libwebsockets-* | head -1)"
  cmake -S "$src" -B "$WORK/lws-b" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_PREFIX_PATH="$PREFIX;$BREW_PREFIX;$OSSL" \
    -DCMAKE_INSTALL_NAME_DIR="$PREFIX/lib" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DOPENSSL_ROOT_DIR="$OSSL" \
    -DLWS_WITH_SSL=ON -DLWS_WITH_SHARED=ON -DLWS_WITH_STATIC=OFF \
    -DLWS_WITHOUT_TESTAPPS=ON -DLWS_WITHOUT_TEST_SERVER=ON \
    -DLWS_WITHOUT_TEST_SERVER_EXTPOLL=ON -DLWS_WITHOUT_TEST_CLIENT=ON \
    -DLWS_WITH_HTTP2=OFF -DLWS_WITH_MINIMAL_EXAMPLES=OFF >/dev/null
  cmake --build "$WORK/lws-b" --parallel "$JOBS" >/dev/null
  cmake --install "$WORK/lws-b" >/dev/null
}

build_cjson
build_mhd
build_nghttp2
build_lws

missing=""
for h in \
  "$PREFIX/include/cjson/cJSON.h" \
  "$PREFIX/include/microhttpd.h" \
  "$PREFIX/include/nghttp2/nghttp2.h" \
  "$PREFIX/include/libwebsockets.h"; do
  [ -f "$h" ] || missing="$missing $h"
done
for l in libcjson.dylib libmicrohttpd.dylib libnghttp2.dylib libwebsockets.dylib; do
  [ -e "$PREFIX/lib/$l" ] || missing="$missing $PREFIX/lib/$l"
done
[ -z "$missing" ] || die "依赖产物不完整：$missing"

PC_ALL="$PREFIX/lib/pkgconfig:$OSSL/lib/pkgconfig:$SQLITE/lib/pkgconfig"
PC_ALL="$PC_ALL:$CURL_P/lib/pkgconfig:$ZSTD/lib/pkgconfig"
INC_ALL="-I$PREFIX/include -I$OSSL/include -I$SQLITE/include"
INC_ALL="$INC_ALL -I$CURL_P/include -I$ZSTD/include"
LIB_ALL="-L$PREFIX/lib -L$OSSL/lib -L$SQLITE/lib -L$CURL_P/lib -L$ZSTD/lib"
PP_ALL="$PREFIX;$OSSL;$SQLITE;$CURL_P;$ZSTD"
if [ -n "$ZLIB" ]; then
  PC_ALL="$PC_ALL:$ZLIB/lib/pkgconfig"
  INC_ALL="$INC_ALL -I$ZLIB/include"
  LIB_ALL="$LIB_ALL -L$ZLIB/lib"
  PP_ALL="$PP_ALL;$ZLIB"
fi

log "base: cmake=$(cmake --version | head -1 | awk '{print $3}') ninja=$(ninja --version) pkgconf=$(pkgconf --version) prefix=$PREFIX"
log "产品依赖: cJSON ${CJSON_VER} / libmicrohttpd ${MHD_VER} / nghttp2 ${NGHTTP2_VER} / libwebsockets ${LWS_VER}"

if [ -n "${GITHUB_ENV:-}" ]; then
  {
    echo "PKG_CONFIG_PATH=$PC_ALL"
    echo "CFLAGS=$INC_ALL"
    echo "LDFLAGS=$LIB_ALL"
    echo "CMAKE_PREFIX_PATH=$PP_ALL"
    echo "OPENSSL_ROOT_DIR=$OSSL"
    echo "AIRY_DEPS_PREFIX=$PREFIX"
  } >> "$GITHUB_ENV"
  log "环境已写入 GITHUB_ENV"
fi
