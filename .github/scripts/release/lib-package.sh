#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# ============================================================================
# 完全体二进制包组装共享函数库（SSoT）
#
# 供 build.sh / build-arch.sh / package-full-release.sh 共享调用，杜绝多脚本
# 各自手写 cp 清单导致的「漏包/多包」漂移（0.1.5 曾出现安装器快照分叉、
# 0.1.6 曾出现跨架构 .so 漏包）。包内内容白名单唯一定义于此。
#
# 依赖约定：
#   - set -euo pipefail 由调用方开启
#   - 包内顶层目录为 agentrt-<去v版本号>，与 install.sh install_binary 对齐
# ============================================================================

# 版本 SSoT：读取 agentrt/VERSION，输出 VERSION_NUM（去 v）与 AIRY_VERSION
pkg_setup_version() {
    local tree="$1"
    local num
    num="$(cat "$tree/VERSION" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$num" ] || { echo "[FAIL] 无法读取 $tree/VERSION"; return 1; }
    VERSION_NUM="$num"
    AIRY_VERSION="${AIRY_VERSION:-v${num}}"
    echo "[INFO] 版本 SSoT: ${AIRY_VERSION}（VERSION_NUM=${VERSION_NUM}）"
}

# ELF 魔数判定（coreutils head/od，零外部依赖）：不使用 file(1)——工具链
# 镜像（.github/docker/qemu-toolchain/ubuntu.Dockerfile）与 ubuntu:20.04
# 基础镜像均无 file，0.1.11-rc.2 实证：file 缺失使下方收集/校验的 ELF 守卫
# 整体空转（所有二进制被静默跳过），包内 0 个运行时 .so 仍假阳性通过。
pkg_is_elf() {
    head -c4 "$1" 2>/dev/null | od -An -tx1 | grep -q '7f 45 4c 46'
}

# 运行时 .so 自包含：遍历 bin/ 全部 ELF 收集依赖并集（各 daemon 依赖库不同，
# 仅以单一参考二进制收集会漏包）；系统核心库豁免。调用后可用
# pkg_verify_deps <out> 校验无未解析依赖。
pkg_runtime_libs() {
    local out="$1" b n p
    # 0.1.6b：容器构建已在容器内按目标 glibc 基线收集 lib/（标记文件
    # 判定）。宿主 ldd 收集会把构建主机更新的系统库带入包内（0.1.6a
    # 实测可移植性破坏：二进制/库要求 GLIBC≥2.38，旧发行版无法运行），
    # 容器产物绝不在宿主重新收集。
    if [ -f "$out/lib/.collected" ]; then
        echo "[INFO] lib/ 已由容器收集（跳过宿主 ldd 收集，保目标 glibc 基线）"
        return 0
    fi
    mkdir -p "$out/lib"
    for b in "$out"/bin/*; do
        [ -f "$b" ] || continue
        # 仅处理 ELF 二进制：脚本（bootstrap 等）ldd 返回非零，pipefail 下
        # 会误触发 set -e 中止（增量复用 out 目录时必现）
        pkg_is_elf "$b" || continue
        ldd "$b" 2>/dev/null | awk '{print $1, $3}' | while read -r n p; do
            case "$n" in
                linux-vdso*|ld-linux*|libc.so.*|libm.so.*|libgcc_s.so.*|libpthread.so.*|librt.so.*|libdl.so.*) continue ;;
            esac
            [ -n "$p" ] && [ -f "$p" ] && cp -f "$p" "$out/lib/" 2>/dev/null || true
        done
    done
}

# 校验包内所有 ELF 无未解析依赖（缺库则警告并返回非零）
pkg_verify_deps() {
    local out="$1" b missing=0 _ldpath=""
    # 0.1.6b：容器收集产物（.collected 标记）必须带包内 lib/ 验证——
    # 宿主 ldd 不知道包内自包含的 .so（libcrypto.so.3 等），不带
    # LD_LIBRARY_PATH 必报"误报 not found"（2026-08-30 实测 8 个二进制）。
    # 用命令前缀注入，不污染调用方环境。
    if [ -f "$out/lib/.collected" ]; then
        _ldpath="$out/lib"
    fi
    for b in "$out"/bin/*; do
        [ -f "$b" ] || continue
        pkg_is_elf "$b" || continue
        if LD_LIBRARY_PATH="${_ldpath:+$_ldpath:}${LD_LIBRARY_PATH:-}" ldd "$b" 2>/dev/null | grep -q "not found"; then
            echo "warn: $(basename "$b") 存在未解析依赖:"
            LD_LIBRARY_PATH="${_ldpath:+$_ldpath:}${LD_LIBRARY_PATH:-}" ldd "$b" 2>/dev/null | grep "not found"
            missing=$((missing + 1))
        fi
    done
    [ "$missing" = "0" ] || { echo "warn: pkg_verify_deps: ${missing} 个二进制存在未解析依赖"; return 1; }
}

# Python 运行时依赖（agents + sdk-python 包体）
pkg_stage_python() {
    local out="$1" root="$2" p
    mkdir -p "$out/lib"
    for p in agent-workload/ecosystem/agents/airymax_agents \
             agent-workload/ecosystem/agents/airymax_agents_rs \
             agent-workload/ecosystem/agents/orchestration \
             agent-workload/sdk/sdk-python/agentrt; do
        [ -d "$root/$p" ] && cp -r "$root/$p" "$out/lib/" || true
    done
}

# 配置模板
pkg_stage_config() {
    local out="$1" root="$2"
    mkdir -p "$out/config"
    cp -f "$root/agent-workload/ecosystem/manager/configs/agentrt.yaml" "$out/config/" 2>/dev/null || true
    cp -f "$root/agent-workload/ecosystem/manager/model/model.yaml" "$out/config/" 2>/dev/null || true
    cp -f "$root/tools/scripts/ops/templates/secrets.env.example" "$out/config/" 2>/dev/null || true
    cp -f "$root/tools/scripts/ops/templates/permission_rules.yaml" "$out/config/" 2>/dev/null || true
}

# daemon 启动编排脚本 + 管理面 full 启动器（install.sh 部署依赖）
pkg_stage_bootstrap() {
    local out="$1" root="$2"
    cp -f "$root/tools/scripts/ops/bin/agentrt-bootstrap.sh" "$out/bin/" 2>/dev/null \
        || echo "warn: agentrt-bootstrap.sh 未找到"
    # full 启动器随包内置（0.1.19 洁净环境 e2e 根因）：缺此文件时 install.sh
    # 生成的 thin 包装只能用 curl 下载 latest/airymaxrt，离线/无 curl 环境
    # status 门禁恒失败。sdk 为发布必需数据，缺失即打包源不完整 → fail-closed。
    cp -f "$root/agent-workload/sdk/tui/scripts/airymaxrt" "$out/bin/airymaxrt-full" \
        || { echo "[FAIL] full 启动器（管理面 SSoT）缺失，包不完整"; return 1; }
    chmod +x "$out/bin/airymaxrt-full"
    # 版本 SSoT 随包落地：解包即用态 launcher 读包根 VERSION（无安装根
    # install.env 时的唯一事实源），缺失即包不完整 → fail-closed。
    cp -f "$root/agent-workload/agentrt/VERSION" "$out/VERSION" \
        || { echo "[FAIL] 版本 SSoT（agentrt/VERSION）缺失，包不完整"; return 1; }
    # 自托管工具链整棵落 share/ops/：二进制包不含源码树，install.sh 的
    # ${AIRY_SRC_DIR}/tools/scripts/ops 分支在纯净机器上永不命中；若不随包
    # 落地，airymaxrt local setup 恒报「安装包缺少 airy-local」，用户侧表现
    # 为「llama 装不上」。airy-local 以 ../{lib,templates} 解析依赖与 pin
    # 清单，故 bin/lib/templates 必须同构保留。
    mkdir -p "$out/share/ops"
    cp -rf "$root/tools/scripts/ops/bin" "$root/tools/scripts/ops/lib" \
           "$root/tools/scripts/ops/templates" "$out/share/ops/" \
        || { echo "[FAIL] 自托管工具链（tools/scripts/ops）缺失，包不完整"; return 1; }
    chmod +x "$out/share/ops/bin/airy-local" 2>/dev/null || true
}

# 自托管工具链落包自证（0.1.21-R06）：只 cp 不校验会让缺件包出库——
# 0.1.20 发行包缺 share/ops/bin/airy-local，用户侧表现为 `airymaxrt local
# setup` 报「安装包缺少 airy-local」。缺件一律 fail-closed，禁止出包。
pkg_verify_ops_assets() {
    local out="$1" miss=0 f
    [ -x "$out/share/ops/bin/airy-local" ] \
        || { echo "[FAIL] 包内缺可执行 share/ops/bin/airy-local"; miss=1; }
    # llama-models.list（用户层）与 llama-models-curated.list（出厂优化名单）
    # 必须同时在包：0.1.21 曾漏落 curated，airy-local 只能列出用户层模型。
    for f in llama-pin.list llama-models.list llama-models-curated.list \
             permission_rules.yaml secrets.env.example; do
        [ -f "$out/share/ops/templates/$f" ] \
            || { echo "[FAIL] 包内缺 share/ops/templates/$f"; miss=1; }
    done
    ls "$out"/share/ops/lib/*.sh >/dev/null 2>&1 \
        || { echo "[FAIL] 包内缺 share/ops/lib/*.sh（airy-local 依赖库）"; miss=1; }
    return "$miss"
}

# 数学计算后端（maths-toolkit：纯 Python + 安装器，无架构依赖）
pkg_stage_toolkit() {
    local out="$1" root="$2"
    mkdir -p "$out/modules"
    cp -rf "$root/agent-workload/ecosystem/markets/tools/maths-toolkit" "$out/modules/" 2>/dev/null || true
}

# 包内 manifest.json（checksum 权威在 latest/manifest.<channel>.json，包内
# 不内嵌校验值，防打包时刻快照漂移）
pkg_make_manifest() {
    local out="$1" version="$2" platform="$3"
    # 0.1.6h：daemon 数量不再硬编码（原写死 "18" 与 release.yml/实际 bin
    # 漂移）——从包内 bin/ 实测 *_d 二进制计数，杜绝清单失实。
    local dcount=0
    for _b in "$out"/bin/*_d; do
        [ -e "$_b" ] || continue
        [ -f "$_b" ] || continue
        dcount=$((dcount + 1))
    done
    cat > "$out/manifest.json" <<EOF
{
  "name": "agentrt",
  "version": "${version}",
  "platform": "${platform}",
  "components": {
    "daemons": "${dcount}",
    "cli": "airy_cli",
    "tui": "agentrt-tui (rust)",
    "atoms": "prebuilt (closed source)",
    "memoryrovol": "prebuilt (commercial, optional)"
  },
  "checksum_source": "latest/manifest.stable.json"
}
EOF
}

# 清理 Python 缓存（__pycache__/.pytest_cache 不入包）
pkg_clean_pyc() {
    local out="$1"
    find "$out" -type d \( -name "__pycache__" -o -name ".pytest_cache" \) \
        -exec rm -rf {} + 2>/dev/null || true
}

# 交叉产物运行时库收集：宿主 ldd 无法分析异架构 ELF（riscv64/aarch64），
# 改用 readelf 解析 NEEDED 并在 sysroot 中定位 .so；系统核心库由目标系统
# 提供（libc/libm/libgcc_s/ld-linux 等），不入包。
# 0.1.6c 系统性修复：必须递归展开传递依赖。旧实现只收 bin 的一层直接
# NEEDED，漏收 libcurl→libidn2/librtmp/libssh/libpsl/libgssapi/libldap/
# libzstd/libbrotli/libz/libssl.so.1.1…（aarch64/riscv64 包实测缺 40+ 库，
# 目标机 daemon exec 即失败 "No such file or directory"）。qemu 容器构建
# 走 ldd 全递归天然完整；交叉收集需等价收敛（BFS 展开至无新依赖）。
pkg_runtime_libs_cross() {
    local out="$1" sysroot="$2" readelf="$3" b n
    mkdir -p "$out/lib"
    # 自动探测 sysroot 的 multiarch 库目录，避免硬编码单架构路径
    # （0.1.6 实测：arm64 交叉产物 .so 未收集，因路径写死 riscv64）。
    # 命名两种：*-linux-gnu（i386/aarch64/riscv64）与
    # arm-linux-gnueabihf（armhf）。glob 无匹配时 ls 返回非零，pipefail
    # 下命令替换继承该码触发 set -e 中止（armv7l 构建实测 exit 2），
    # 必须 || true 兜底再回退下一候选。
    local archdir
    archdir="$(ls -d "$sysroot"/usr/lib/*-linux-gnu 2>/dev/null | head -1 || true)"
    [ -n "$archdir" ] || archdir="$(ls -d "$sysroot"/usr/lib/*-gnueabihf 2>/dev/null | head -1 || true)"
    [ -n "$archdir" ] || archdir="$sysroot/usr/lib"

    # 依赖队列（BFS）：幂等入队 + 递归展开
    local queue=() i=0
    local enqueue
    enqueue() { # <soname>
        local s="$1"
        case " ${queue[*]} " in *" $s "*) ;; *) queue+=("$s") ;; esac
    }
    local expand
    expand() { # <elf 路径>
        local elf="$1"
        while read -r s; do
            enqueue "$s"
        done < <("$readelf" -d "$elf" 2>/dev/null | awk '/NEEDED/ {print $5}' | tr -d '[]' \
            | grep -vE '^(libc\.so|libm\.so|libgcc_s\.so|libpthread\.so|librt\.so|libdl\.so|libresolv\.so|ld-linux)')
    }

    # 入队：全部 bin 的直接 NEEDED
    for b in "$out"/bin/*; do
        [ -f "$b" ] || continue
        pkg_is_elf "$b" || continue
        expand "$b"
    done
    # BFS 展开：复制队列库，并递归解析其自身 NEEDED（传递依赖）
    while [ "$i" -lt "${#queue[@]}" ]; do
        n="${queue[$i]}"; i=$((i + 1))
        [ -f "$out/lib/$n" ] && continue
        if [ -f "$archdir/$n" ]; then
            cp -f "$archdir/$n" "$out/lib/" 2>/dev/null || true
            expand "$archdir/$n"
        else
            echo "warn: sysroot 缺依赖 ${n}（${archdir}）"
        fi
    done
    echo "交叉运行时库收集完成: $(ls "$out/lib" 2>/dev/null | wc -l) 个（含递归传递依赖）"
}

# 校验交叉产物无未解析依赖（fail-closed）：bin 与 lib 全部 ELF 的 NEEDED
# 均在包内 lib/ 或系统核心库，任一缺失返回 1（构建中止，杜绝缺陷包出库）。
pkg_verify_deps_cross() {
    local out="$1" readelf="$2" tmp bad=0 f
    tmp="$(mktemp)"
    for f in "$out"/bin/* "$out"/lib/*; do
        [ -f "$f" ] || continue
        pkg_is_elf "$f" || continue
        "$readelf" -d "$f" 2>/dev/null | awk '/NEEDED/ {print $5}' | tr -d '[]' \
            | grep -vE '^(libc\.so|libm\.so|libgcc_s\.so|libpthread\.so|librt\.so|libdl\.so|libresolv\.so|ld-linux)' \
            >> "$tmp"
    done
    while read -r n; do
        [ -f "$out/lib/$n" ] || { echo "warn: 包内缺依赖 $n"; bad=1; }
    done < <(sort -u "$tmp")
    rm -f "$tmp"
    return $bad
}

# 完整包组装（bin/lib/config/modules/manifest/架构标记一次到位）
# 可选第 5/6 参数 readelf/sysroot：提供则按交叉产物收集 .so（宿主 ldd 不可用）
pkg_assemble_full() {
    local out="$1" version="$2" platform="$3" root="$4"
    if [ -n "${5:-}" ] && [ -n "${6:-}" ]; then
        pkg_runtime_libs_cross "$out" "$6" "$5"
        # fail-closed：交叉产物任一 NEEDED 未解析即中止构建（0.1.6c 缺陷
        # 根因是验证被 || true 吞掉——缺 40+ 传递依赖的包照样出库）
        if ! pkg_verify_deps_cross "$out" "$5"; then
            echo "[FAIL] 交叉产物存在未解析依赖，构建中止"; exit 1
        fi
    else
        pkg_runtime_libs "$out"
        # fail-closed 与交叉路径一致：容器收集产物任一未解析依赖同样
        # 中止构建（杜绝 qemu/ldd 路径静默出缺陷包）
        if ! pkg_verify_deps "$out"; then
            echo "[FAIL] 产物存在未解析依赖，构建中止"; exit 1
        fi
    fi
    pkg_stage_python "$out" "$root"
    pkg_stage_config "$out" "$root"
    pkg_stage_bootstrap "$out" "$root"
    pkg_stage_toolkit "$out" "$root"
    if ! pkg_verify_ops_assets "$out"; then
        echo "[FAIL] 自托管工具链不完整，构建中止"; exit 1
    fi
    pkg_make_manifest "$out" "$version" "$platform"
    pkg_clean_pyc "$out"
    # 架构标记单一：stage 目录三架构共用（build.sh stage-<ver>），
    # 先清历史标记防跨架构污染（0.1.5a 实测 x86_64 包混入 platform-riscv64）
    rm -f "$out"/platform-*
    touch "$out/platform-${platform#linux-}"
}

# 打包：在 stage 目录内对 out 顶层目录打 tar.gz 至 dist，并生成 .sha256
pkg_tar_package() {
    local stage="$1" out_name="$2" dist="$3" tarball="$4"
    mkdir -p "$dist"
    ( cd "$stage" && tar -czf "$dist/$tarball" "$out_name" )
    ( cd "$dist" && sha256sum "$tarball" > "$tarball.sha256" )
}
