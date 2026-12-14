#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# gate:ci A-4 测试隔离门禁（§17.1 A-4 / P-F③④ + P-I②）
#
# 背景：测试此前直接写真实 $HOME（存量污染：~/.airymaxrt/data/agentrt 下
# logs/state/cache/tui/hall 等由 daemons 与 CLI 用例落盘；~/.airymaxrt-signing
# 与 ~/.config/airymax-release.env 由发布签名工具落盘），门禁只有「正向跑通」
# 判据，把门禁改坏也不会判红。
#
# 本脚本提供三件事：
#   1. 隔离跑：把 HOME / XDG_* / TMPDIR（Windows 另有 LOCALAPPDATA / APPDATA /
#      USERPROFILE，且用盘符路径）重定向到沙箱目录后执行被测命令，跑完比对
#      真实用户目录的快照（路径集合 + type/size/mtime），**出现新条目**即判红。
#      既有条目的属性变化不进判据——日志、状态文件在正常运行时本来就会追加，
#      把「变化」也判红会让门禁永远红，那是把判据写成噪声。不用 inode 比对：
#      overlayfs 与容器层会复用/漂移 inode。
#   2. 两腿独立：tests 腿（除 cli_ 前缀的全部用例）与 tools 腿（^cli_）
#      各写一份 verdict；verify 子命令要求两腿都存在且 PASS，缺一腿判红。
#   3. 反例注入：selftest 用探针故意写真实 $HOME，门禁必须判红；探针未被
#      拦下则说明门禁自身失效，selftest 判 FAIL。
#
# 回退：AIRY_GATE_SELFTEST=0 可跳过反例注入（仅排障），CI 中禁止关闭。
#
# 用法：
#   gate_home_isolate.sh run --leg tests|tools [--verdict-dir DIR] -- CMD...
#   gate_home_isolate.sh selftest [--verdict-dir DIR]
#   gate_home_isolate.sh verify --verdict-dir DIR
#
# 退出码：0 通过；1 门禁判红；2 用法错误。

set -u

A4_LEGS="tests tools"
A4_SNAP_OPTS="-mindepth 1"
# 快照范围（判据边界，须与判据一起评审）：
#   1) 产品可写根**递归**（深度不限）：历史上全部越界写入都落在这些树里；
#   2) `$HOME` 只扫 A4_HOME_DEPTH 层：抓新增顶层条目与 XDG 位置
#      （如 `.config/airymax-release.env`）。
#   3) OS 自管子树不判：`Library` / `.Trash` / Windows 容器目录与配置单元
#      文件（见 a4_drop_os_home——是否出现取决于镜像状态，判它会让同一棵树
#      在 A 机绿、B 机红）。
# 为什么不全量递归：BSD/macOS find 没有 -printf，取属性要逐文件 stat；
# macOS runner 的 `~/Library` 有十万级条目，一次全量快照要几十分钟，门禁会
# 退化成「跑不完」——那是另一种失效。限定范围后两平台耗时同量级，范围本身
# 写在判据里可审计。代价：写在无关深目录（如 `~/Documents/a/b/c`）不会被
# 检出，这一层由 selftest 的反例注入与人工评审兜住，不假装已覆盖。
A4_HOME_DEPTH="${AIRY_A4_HOME_DEPTH:-2}"
A4_ROOT_PATTERNS=('.airymaxrt*' '.airymaxrt-signing*')
# 平台数据根（Windows）：产品根在那里叫 `%LOCALAPPDATA%\airymaxrt`（无点前缀），
# 既不在 `$HOME` 的浅扫深度内、也不匹配 `.airymaxrt*`——不单列就等于 Windows
# 腿上这条判据只看得见「命令能写到的位置」，看不见产品真正落盘处。
# 真值在脚本启动时取，因为沙箱子进程会改写这两个变量。
A4_REAL_LOCALAPPDATA="${LOCALAPPDATA:-}"
A4_REAL_APPDATA="${APPDATA:-}"
A4_DATA_NAMES='airymaxrt AirymaxRT AgentRT agentrt .airymaxrt .airymaxrt-signing'
# 白名单（相对真实 $HOME 的 glob）：只允许「与测试无关、会被系统/用户会话
# 并发改动」的易变文件。测试自身写出的文件一律不得入白——必须隔离或改用例，
# 否则门禁失明。白名单即门禁的一部分，增删须随本脚本一起评审。
A4_WHITE_PATTERNS=(
    '.bash_history'
    '.Xauthority'
    '.sudo_as_admin_successful'
    # CI 自带树：runner 在 $HOME 下自写诊断日志与检出/构建目录（GitHub
    # hosted runner 的 HOME 即 /home/runner），与用例无关且并发变动。
    # 白名单只放行宿主自带树，$HOME 下的应用/配置路径仍逐条判红。
    'actions-runner/*'
    'work/*'
)

a4_usage() {
    sed -n '23,28p' "$0"
    exit 2
}

# 平台路径形式：Windows 原生进程只认盘符路径。MSYS 只翻译命令行参数，
# 环境变量原样透传——给原生进程一个 `/d/a/...` 等于给了一个不存在的盘符，
# 于是「隔离」退化成「让被测程序到处失败」，测出来的红是假的。
a4_win_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -w "$1"
    else
        printf '%s' "$1"
    fi
}

# 沙箱骨架：run 与 selftest 共用一份目录清单（两处各写一份必然漂移）。
a4_sandbox_prep() {
    local sb="$1"
    rm -rf "$sb"
    mkdir -p "$sb/home" "$sb/tmp" "$sb/xdg/config" \
        "$sb/xdg/cache" "$sb/xdg/data" "$sb/xdg/state" \
        "$sb/xdg/runtime" || return 1
    if [ -n "$A4_REAL_LOCALAPPDATA" ]; then
        mkdir -p "$sb/localappdata" "$sb/appdata" || return 1
    fi
    chmod 700 "$sb/xdg/runtime" 2>/dev/null || true
    return 0
}

# 沙箱子环境：POSIX 三件（HOME/XDG/TMP）之外，Windows 还要把原生进程读的
# 那几个变量指到沙箱，且用盘符路径。
a4_env_export() {
    local sb="$1"
    export HOME="$sb/home"
    export XDG_CONFIG_HOME="$sb/xdg/config"
    export XDG_CACHE_HOME="$sb/xdg/cache"
    export XDG_DATA_HOME="$sb/xdg/data"
    export XDG_STATE_HOME="$sb/xdg/state"
    export XDG_RUNTIME_DIR="$sb/xdg/runtime"
    export TMPDIR="$sb/tmp" TMP="$sb/tmp" TEMP="$sb/tmp"
    if [ -n "$A4_REAL_LOCALAPPDATA" ]; then
        export LOCALAPPDATA
        LOCALAPPDATA=$(a4_win_path "$sb/localappdata")
        export APPDATA
        APPDATA=$(a4_win_path "$sb/appdata")
        export USERPROFILE
        USERPROFILE=$(a4_win_path "$sb/home")
        TMP=$(a4_win_path "$sb/tmp")
        TEMP=$TMP
        export TMP TEMP
    fi
    return 0
}

# 真实 HOME：CI 里即 runner 的 HOME；测试机可用 REAL_HOME 覆盖。
a4_real_home() {
    printf '%s\n' "${REAL_HOME:-$HOME}"
}

a4_default_vdir() {
    printf '%s\n' "${RUNNER_TEMP:-/tmp}/airy-gate-a4"
}

# 单棵树取数：路径集合 + 类型 + size + mtime。符号链接不跟随（find 缺省 -P），
# 避免逃逸到 HOME 外。GNU find 有 -printf 时单进程直出；BSD/macOS 用一次性
# `stat -f` 批量取（一次进程取多个文件），不再逐文件 fork——那正是 macOS 上
# 门禁跑不完的根因。
a4_emit() {
    local root="$1" depth="$2" md=""
    [ "$depth" -gt 0 ] && md="-maxdepth $depth"
    if find "$root" -maxdepth 0 -printf '' >/dev/null 2>&1; then
        find "$root" $md $A4_SNAP_OPTS -printf '%y\t%s\t%T@\t%p\n' 2>/dev/null
        return 0
    fi
    find "$root" $md $A4_SNAP_OPTS -exec stat -f '%HT|%z|%m|%N' {} + 2>/dev/null |
        awk -F'|' '{
            t = substr($1, 1, 1)
            printf "%s\t%s\t%s\t%s\n", (t == "D" ? "d" : (t == "R" ? "f" : "o")), $2, $3, $4
        }'
}

# 平台数据根的具体路径（调用时求值：父进程环境未被沙箱改写）。
a4_data_roots() {
    local base pat
    for base in "$A4_REAL_LOCALAPPDATA" "$A4_REAL_APPDATA"; do
        [ -n "$base" ] || continue
        for pat in $A4_DATA_NAMES; do
            [ -e "$base/$pat" ] && printf '%s\n' "$base/$pat"
        done
    done
    return 0
}

# 滤掉 OS 自己管理的家目录子树：`Library`（macOS）与 `.Trash`。
#
# 依据是一次真实判红：macOS 腿曾因「新建 ~/Library/Preferences」被判污染。
# 该目录不是产品根（macOS 上产品根仍是 ~/.airymaxrt），而是 CoreFoundation
# 偏好服务按目录服务解析出的家目录写的；它与被测用例是否守规矩无关，且是否
# 出现取决于 runner 镜像此前有没有被任何进程碰过——判它等于让门禁的结论
# 随镜像状态漂移，同一棵树在 A 机绿、B 机红。判据宁可不覆盖这类路径，也不
# 能变成噪声源；产品真正落盘的两处（~/.airymaxrt* 与平台数据根）仍逐条判红。
a4_drop_os_home() {
    # Windows 侧再放行三处**容器目录本身**：`AppData` 与它的 `Local`/`Roaming`。
    # 依据是一次真实判红（windows 腿 run 48944417141）：这三个容器目录只在补上
    # Windows 准入判定、daemon 真能派生之后才出现——启动子进程会经 shell/COM
    # 解析已知文件夹路径，SHGetKnownFolderPath 不读 LOCALAPPDATA/APPDATA 环境
    # 变量，于是真实 profile 下的容器目录被物化。它不承载产品状态，且是否出现
    # 取决于镜像此前有没有被任何进程碰过。
    #
    # 只丢容器本身，不丢子树：HOME 浅扫本来只到第 2 层，容器下的条目不在扫描面
    # 内；而产品真正落盘的 `%LOCALAPPDATA%\<产品名>` 由 a4_data_roots 在**快照
    # 时刻**递归取（即测试跑完之后），新建的产品根照样进判据。因此这条放行
    # 不削弱「测试不得写真实产品状态」的承诺。
    #
    # 再放行 Windows 用户配置单元的注册表文件本身（仅 HOME 根层）：`ntuser.dat`
    # 及其 `ntuser.ini` / `.LOG1` / `.LOG2` / `{GUID}.TM.blf` / `.regtrans-ms`。
    # 依据是一次真实判红（windows 腿 run 49221517464，issue 3240）：
    # `ntuser.dat.LOG1` 在 ctest 窗口内被写，但这几个文件由注册表子系统以独占
    # 句柄持有，用户态进程既不能创建也不能改写——它们出现与否只取决于 OS 何时
    # 刷配置单元日志，与被测用例是否守规矩无关。放行它们不可能掩盖测试对 HOME
    # 的写入：同名文件落在产品根下（如 `~/.airymaxrt/data/ntuser.dat.LOG1`）
    # 仍逐条判红，这一条由 selftest 的判据边界自证逐项断言。
    awk -F'\t' -v lib="$1/Library" -v trash="$1/.Trash" \
        -v wapp="$1/AppData" -v wloc="$1/AppData/Local" \
        -v wroam="$1/AppData/Roaming" \
        -v hlow="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" \
        -v hive='^ntuser[.](ini|dat([.]log[12]|[{][^}]*[}][.](tm[.]blf|regtrans-ms|tmcontainer[0-9]+[.]regtrans-ms))?)$' '
        $4 == lib || index($4, lib "/") == 1 { next }
        $4 == trash || index($4, trash "/") == 1 { next }
        $4 == wapp || $4 == wloc || $4 == wroam { next }
        {
            leaf = tolower($4)
            if (index(leaf, hlow "/") == 1 &&
                substr(leaf, length(hlow) + 2) ~ hive) next
            print
        }'
}

# 快照：产品可写根递归 + 平台数据根递归 + HOME 浅扫，合并去重后排序（同一
# 文件可能被两条路径各取一次，重复行会让差异比较把「没变」误判成「变了」）。
a4_snap() {
    local home="$1" out="$2" pat root
    : >"$out"
    for pat in "${A4_ROOT_PATTERNS[@]}"; do
        for root in "$home"/$pat; do
            [ -e "$root" ] || continue
            a4_emit "$root" 0 >>"$out"
        done
    done
    a4_data_roots >"$out.roots"
    while IFS= read -r root; do
        [ -n "$root" ] || continue
        a4_emit "$root" 0 >>"$out"
    done <"$out.roots"
    rm -f "$out.roots"
    a4_emit "$home" "$A4_HOME_DEPTH" | a4_drop_os_home "$home" >>"$out"
    LC_ALL=C sort -u -o "$out" "$out"
}

# 白名单：相对 HOME 的 glob，命中的新增条目不判红。
a4_skip() {
    local rel="$1" pat
    for pat in "${A4_WHITE_PATTERNS[@]}"; do
        # shellcheck disable=SC2254
        case "$rel" in $pat) return 0 ;; esac
    done
    return 1
}

# 比对快照，输出未白名单的新增条目（既有条目的属性变化不进判据）。
a4_diff() {
    local home="$1" before="$2" after="$3" out="$4"
    : >"$out"
    # comm -13：只取 after 独有的行，即「本轮执行才出现的条目」。
    # 既有条目的属性变化不在此列（见文件头：追加类写入属正常运行）。
    comm -13 "$before" "$after" >"$out.raw"
    while IFS= read -r line; do
        local path rel
        path=${line##*$'\t'}
        rel=${path#"$home"/}
        a4_skip "$rel" || printf '%s\n' "$line" >>"$out"
    done <"$out.raw"
    rm -f "$out.raw"
}

a4_verdict_dir() {
    local vdir="$1"
    mkdir -p "$vdir" || return 1
    printf '%s\n' "$vdir"
}

a4_write_verdict() {
    local vdir="$1" leg="$2" verdict="$3" detail="$4"
    printf '%s\n' "$verdict" >"$vdir/leg-$leg.verdict"
    printf '%s\n' "$detail" >>"$vdir/leg-$leg.verdict"
}

a4_run() {
    local leg="" vdir="" sandbox rc
    while [ $# -gt 0 ]; do
        case "$1" in
            --leg) leg="$2"; shift 2 ;;
            --verdict-dir) vdir="$2"; shift 2 ;;
            --) shift; break ;;
            *) echo "gate_home_isolate: 未知参数 $1" >&2; a4_usage ;;
        esac
    done
    [ -n "$leg" ] && [ $# -gt 0 ] || a4_usage
    case " $A4_LEGS " in *" $leg "*) ;; *) echo "gate_home_isolate: 未知腿 $leg" >&2; a4_usage ;; esac
    [ -n "$vdir" ] || vdir=$(a4_default_vdir)
    vdir=$(a4_verdict_dir "$vdir") || exit 1

    local home
    home=$(a4_real_home)
    sandbox="$vdir/sandbox-$leg"
    a4_sandbox_prep "$sandbox" || exit 1

    a4_snap "$home" "$vdir/snap-$leg.before"

    echo "::group::A-4 $leg 腿隔离执行（HOME=$sandbox/home）"
    (
        a4_env_export "$sandbox"
        "$@"
    )
    rc=$?
    echo "::endgroup::"

    a4_snap "$home" "$vdir/snap-$leg.after"
    local offenders="$vdir/offenders-$leg.txt"
    a4_diff "$home" "$vdir/snap-$leg.before" "$vdir/snap-$leg.after" "$offenders"

    if [ -s "$offenders" ]; then
        echo "::error::A-4 $leg 腿写入了真实 HOME（${home}）："
        head -40 "$offenders" | sed 's/^/::error::  /'
        a4_write_verdict "$vdir" "$leg" FAIL "真实 HOME 新增 $(( $(wc -l <"$offenders") )) 项"
        return 1
    fi
    if [ $rc -ne 0 ]; then
        echo "::error::A-4 $leg 腿用例自身失败 rc=$rc"
        a4_write_verdict "$vdir" "$leg" FAIL "用例失败 rc=$rc"
        return 1
    fi
    a4_write_verdict "$vdir" "$leg" PASS "隔离执行且真实 HOME 零新增"
    echo "A-4 $leg 腿：PASS（真实 HOME 零新增）"
    return 0
}

a4_probe() {
    # 反例注入：故意写真实 $HOME；必须被 run 的比对拦下。
    # 入参是快照用的真实 HOME——不能在这里读 $HOME，沙箱已把它改掉。
    local home="$1"
    printf 'airy gate selftest probe\n' >"$home/.airy_gate_selftest_probe"
    echo "probe wrote $home/.airy_gate_selftest_probe"
}

# 判据边界自证：放行规则若写得过宽，门禁就退化成失明。用合成快照断言两件事——
# OS 托管的配置单元文件被放行，产品根下的同名文件与普通写入仍被判红。
a4_filter_selftest() {
    local home="$1" tmp n
    tmp="$(mktemp)" || return 1
    {
        printf 'f\t1\t0\t%s/ntuser.dat.LOG1\n' "$home"
        printf 'f\t1\t0\t%s/NTUSER.DAT.LOG2\n' "$home"
        printf 'f\t1\t0\t%s/ntuser.ini\n' "$home"
        printf 'f\t1\t0\t%s/ntuser.dat{1234}.TM.blf\n' "$home"
        printf 'f\t1\t0\t%s/.airymaxrt/data/ntuser.dat.LOG1\n' "$home"
        printf 'f\t1\t0\t%s/.airy_gate_filter_probe\n' "$home"
    } >"$tmp"
    n=$(a4_drop_os_home "$home" <"$tmp" | wc -l | tr -d ' ')
    rm -f "$tmp"
    if [ "$n" = "2" ]; then
        echo "A-4 判据边界：PASS（放行 OS 托管项 4 项，产品根同名与普通写入仍判红 2 项）"
        return 0
    fi
    echo "::error::A-4 判据边界：FAIL——判据应保留 2 项，实际 ${n} 项（放行规则过宽或失效）"
    return 1
}

a4_selftest() {
    local vdir=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --verdict-dir) vdir="$2"; shift 2 ;;
            *) a4_usage ;;
        esac
    done
    [ -n "$vdir" ] || vdir=$(a4_default_vdir)
    vdir=$(a4_verdict_dir "$vdir") || exit 1

    if [ "${AIRY_GATE_SELFTEST:-1}" = "0" ]; then
        echo "A-4 selftest：SKIP（AIRY_GATE_SELFTEST=0，仅排障；CI 中禁止关闭）"
        printf 'SKIP\n' >"$vdir/selftest.verdict"
        return 0
    fi

    local home
    home=$(a4_real_home)
    rm -f "$home/.airy_gate_selftest_probe"

    if ! a4_filter_selftest "$home"; then
        printf 'FAIL\n判据边界自证失败\n' >"$vdir/selftest.verdict"
        return 1
    fi

    # 快照 → 探针 → 比对：探针只写真实 $HOME，隔离沙箱内的写不算污染。
    local sandbox="$vdir/sandbox-selftest"
    a4_sandbox_prep "$sandbox" || exit 1
    a4_snap "$home" "$vdir/snap-selftest.before"
    (
        a4_env_export "$sandbox"
        a4_probe "$home"
    ) >"$vdir/selftest.log" 2>&1
    a4_snap "$home" "$vdir/snap-selftest.after"
    a4_diff "$home" "$vdir/snap-selftest.before" "$vdir/snap-selftest.after" \
        "$vdir/offenders-selftest.txt"

    rm -f "$home/.airy_gate_selftest_probe"
    if [ -s "$vdir/offenders-selftest.txt" ]; then
        echo "A-4 selftest：PASS（探针被拦下，门禁有效）"
        printf 'PASS\n探针被拦下\n' >"$vdir/selftest.verdict"
        return 0
    fi
    echo "::error::A-4 selftest：FAIL——探针写入真实 HOME 未被拦下，门禁自身失效"
    printf 'FAIL\n探针未被拦下\n' >"$vdir/selftest.verdict"
    return 1
}

a4_verify() {
    local vdir=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --verdict-dir) vdir="$2"; shift 2 ;;
            *) a4_usage ;;
        esac
    done
    [ -n "$vdir" ] || vdir=$(a4_default_vdir)

    local fail=0 leg f
    for leg in $A4_LEGS; do
        f="$vdir/leg-$leg.verdict"
        if [ ! -f "$f" ]; then
            echo "::error::A-4 缺 $leg 腿结论（$f 不存在）"
            fail=1
            continue
        fi
        if [ "$(head -1 "$f")" != "PASS" ]; then
            echo "::error::A-4 $leg 腿判红：$(head -1 "$f")"
            fail=1
        else
            echo "A-4 $leg 腿：PASS"
        fi
    done
    f="$vdir/selftest.verdict"
    if [ -f "$f" ]; then
        if [ "$(head -1 "$f")" = "FAIL" ]; then
            echo "::error::A-4 反例注入判红：门禁自身失效"
            fail=1
        else
            echo "A-4 反例注入：$(head -1 "$f")"
        fi
    elif [ "${AIRY_GATE_SELFTEST:-1}" != "0" ]; then
        echo "::error::A-4 缺反例注入结论（selftest 未执行）"
        fail=1
    fi
    return $fail
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
    run) a4_run "$@" ;;
    selftest) a4_selftest "$@" ;;
    verify) a4_verify "$@" ;;
    *) a4_usage ;;
esac
