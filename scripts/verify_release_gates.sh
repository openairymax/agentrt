#!/usr/bin/env bash

set -u

PASS=0
FAIL=0
SKIP=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ok()   { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$1"; }
skip() { SKIP=$((SKIP+1)); printf '  [SKIP] %s\n' "$1"; printf '%s\n' "$1" >>"$TMP/skip.log"; }
section() { printf '\n[组%s] %s\n' "$1" "$2"; }

INSTALL="$ROOT/scripts/install.sh"
INSTALL_PS1="$ROOT/scripts/install.ps1"
LATEST_RT="$ROOT/latest/airymaxrt"
CLI="$ROOT/tools/airy_cli"

SDK_AIRYMAXRT="${AIRY_GATE_SDK_AIRYMAXRT:-}"
SDK_EXPLICIT=0
[ -n "$SDK_AIRYMAXRT" ] && SDK_EXPLICIT=1
if [ "$SDK_EXPLICIT" -eq 0 ]; then
    for _cand in "$ROOT/../sdk/tui/scripts/airymaxrt" \
                 "$ROOT/agent-workload/sdk/tui/scripts/airymaxrt"; do
        if [ -f "$_cand" ]; then SDK_AIRYMAXRT="$_cand"; break; fi
    done
fi

sdk_ready() {
    if [ "$SDK_EXPLICIT" -eq 1 ] && [ ! -f "$SDK_AIRYMAXRT" ]; then
        return 2
    fi
    [ -f "$SDK_AIRYMAXRT" ] && return 0
    return 1
}

SDK_CONSOLE="${AIRY_GATE_CONSOLE_DIR:-}"
if [ -z "$SDK_CONSOLE" ]; then
    for _cand in "$ROOT/../sdk/console" "$ROOT/agent-workload/sdk/console"; do
        if [ -d "$_cand" ]; then SDK_CONSOLE="$_cand"; break; fi
    done
fi

# tui 源树根（U/V/V2/W/Y 组结构判据的取料基点）：
# 本地 hub 布局 agentrt 与 sdk 同级；CI 取料物化于 agent-workload/sdk。
TUI_SRC="${AIRY_GATE_TUI_SRC:-}"
if [ -z "$TUI_SRC" ]; then
    for _cand in "$ROOT/../sdk/tui" "$ROOT/agent-workload/sdk/tui"; do
        if [ -d "$_cand/src" ]; then TUI_SRC="$_cand"; break; fi
    done
fi

extract_fn() { # <file> <fnname> <outfile>
    sed -n "/^$2() {/,/^}$/p" "$1" > "$3"
}

# _arch_warn_unknown 的 SSoT 是告警文案，呈现设施按宿主各异（install.sh
# 直写 stderr，启动器走 log warn）。逐字节比对会把这种差异判成漂移，
# 故该函数的判据在此单点声明，sdk 检出与否两个分支共用。
warn_text_ok() { # <files...>
    for _f in "$@"; do
        grep -q '用户空间位宽未知' "$_f" || return 1
    done
}

# 0.1.19 刀H：gateway 派发面已迁出机制核，寄宿 products/gateway-dispatch 产品件
# （hub 布局下 agentrt 与 products 同级）。独立检出缺产品件时，相关判据
# 以三路径探测兜底（hub 同级 / CI 取料物化 agent-workload/products / 历史
# gateway/src/biz），缺一即 fail-closed。
GW_DISPATCH="${AIRY_GATE_PRODUCTS_DISPATCH:-}"
if [ -z "$GW_DISPATCH" ]; then
    for _cand in "$ROOT/../products/gateway-dispatch" \
                 "$ROOT/agent-workload/products/gateway-dispatch" \
                 "$ROOT/gateway/src/biz"; do
        if [ -d "$_cand" ]; then GW_DISPATCH="$_cand"; break; fi
    done
fi
DISPATCH_FACE() { # <相对路径> → 派发面文件绝对路径（探测基点内直取）
    printf '%s' "${GW_DISPATCH:-$ROOT/gateway/src/biz}/$1"
}

_missing=0
for _f in "$INSTALL" "$INSTALL_PS1" "$LATEST_RT" \
          "$CLI/src/chat/cli_chat_tools.c" \
          "$CLI/src/cmd/cli_gw.c" \
          "$CLI/include/cli_internal.h" \
          "$CLI/src/chat/cli_chat_usage.c" \
          "$CLI/src/chat/cli_chat_history.c" \
          "$ROOT/packaging/npm/package.json" \
          "$ROOT/packaging/npm/bin/airymaxrt.js"; do
    if [ ! -f "$_f" ]; then
        printf '  [FAIL] 结构性文件缺失: %s\n' "$_f"
        _missing=1
    fi
done
if [ "$_missing" -eq 1 ]; then
    printf '\n门禁汇总: PASS=%d FAIL>0（结构性文件缺失，中止逐条检查）\n' "$PASS"
    exit 1
fi

section "A" "9.2/I-01 install.sh 前向兼容（安装/启动问题：函数先定义后调用）"

if bash -n "$INSTALL" 2>/dev/null; then
    ok "A1 bash -n 语法零错"
else
    bad "A1 install.sh 存在语法错误"
fi

_err="$TMP/help.err"
if bash "$INSTALL" --help >/dev/null 2>"$_err" \
   && ! grep -q 'command not found' "$_err"; then
    ok "A2 --help 快速路径 rc=0 且 stderr 零 command not found（本地帮助路径零网络）"
else
    bad "A2 --help 运行失败或 stderr 出现 command not found（前向兼容破裂）"
fi

if awk '
    /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { lastdef = NR }
    /^main "\$@"$/ { mainline = NR }
    END { exit !(mainline > 0 && lastdef > 0 && lastdef < mainline) }
' "$INSTALL"; then
    ok "A3 全部顶层函数定义行号 < main 调用行（curl 管道 bash 直跑形态）"
else
    bad "A3 存在函数定义晚于 main 调用行（直跑会 command not found）"
fi

section "B" "9.3/I-02① 架构检测 + 平台键/标记判定 + 体积渲染三副本逐字节一致（install.sh / latest / sdk）"

for _fn in _uspace_bits _loader_exists _arch_warn_unknown detect_arch assess_hardware detect_accel \
           plat_markers arch_markers_ok human_size plat_name plat_legacy_name; do
    extract_fn "$INSTALL"   "$_fn" "$TMP/a_$_fn"
    extract_fn "$LATEST_RT" "$_fn" "$TMP/b_$_fn"

    case "$(sdk_ready; echo $?)" in
        0)
            extract_fn "$SDK_AIRYMAXRT" "$_fn" "$TMP/c_$_fn"
            if [ "$_fn" = "_arch_warn_unknown" ]; then
                if warn_text_ok "$TMP/a_$_fn" "$TMP/b_$_fn" "$TMP/c_$_fn"; then
                    ok "B($_fn) 三副本检测语义一致（呈现设施各异：printf>&2 / log warn，SSoT=文案）"
                else
                    bad "B($_fn) 告警文案漂移"
                fi
            elif [ "$_fn" = "assess_hardware" ]; then
                _w=0
                for _g in "$TMP/a_$_fn" "$TMP/b_$_fn" "$TMP/c_$_fn"; do
                    grep -q 'hw.memsize' "$_g" && grep -q '拒绝静默降级' "$_g" || _w=1
                done
                if [ "$_w" -eq 0 ] && cmp -s "$TMP/a_$_fn" "$TMP/b_$_fn" && cmp -s "$TMP/a_$_fn" "$TMP/c_$_fn"; then
                    ok "B($_fn) 三副本逐字节一致且含 sysctl 回退+显式失败守卫（macOS 探测 SSoT）"
                else
                    bad "B($_fn) 副本漂移或缺失 macOS 探测守卫（sysctl 回退/显式失败）"
                fi
            elif cmp -s "$TMP/a_$_fn" "$TMP/b_$_fn" && cmp -s "$TMP/a_$_fn" "$TMP/c_$_fn"; then
                ok "B($_fn) 三副本提取 cmp 逐字节一致"
            else
                bad "B($_fn) 三副本存在漂移（install.sh / latest/airymaxrt / sdk airymaxrt）"
            fi
            ;;
        1)
            if [ "$_fn" = "_arch_warn_unknown" ]; then
                if warn_text_ok "$TMP/a_$_fn" "$TMP/b_$_fn"; then
                    skip "B($_fn) 仓内两副本文案一致（sdk 未检出，跨仓比对跳过）"
                else
                    bad "B($_fn) 告警文案漂移"
                fi
            elif cmp -s "$TMP/a_$_fn" "$TMP/b_$_fn"; then
                skip "B($_fn) 仓内两副本一致（sdk 未检出，跨仓比对跳过）"
            else
                bad "B($_fn) 仓内两副本漂移（install.sh / latest/airymaxrt）"
            fi
            ;;
        *)
            bad "B($_fn) AIRY_GATE_SDK_AIRYMAXRT 显式指定但文件缺失: $SDK_AIRYMAXRT"
            ;;
    esac
done

section "B2" "P0 安装根 SSoT（安装/重装/更新定位同一实例；跨根候选零残留）"

_ghost=""
for _f in "$INSTALL" "$LATEST_RT" \
          "$ROOT/commons/platform/src/platform_paths.c"; do
    [ -f "$_f" ] || continue
    if sed -e 's/^[[:space:]]*#.*$//' -e 's/^[[:space:]]*\*.*$//' "$_f" \
       | grep -Eq '\.airymaxrt/config/install\.env|\.local/share/airymaxrt'; then
        _ghost="$_ghost $_f"
    fi
done
if [ -z "$_ghost" ]; then
    ok "B2-0 跨根候选零残留（install.sh / latest + commons/platform_paths.c）"
else
    bad "B2-0 跨根候选残留（幽灵根劫持命门）:${_ghost}"
fi

_anchor_missing=""
for _f in "$INSTALL" "$LATEST_RT"; do
    grep -q '}/\.\./config/install\.env' "$_f" || _anchor_missing="$_anchor_missing $_f"
done
case "$(sdk_ready; echo $?)" in
    0) grep -q '}/\.\./config/install\.env' "$SDK_AIRYMAXRT" \
           || _anchor_missing="$_anchor_missing $SDK_AIRYMAXRT" ;;
esac
if [ -z "$_anchor_missing" ]; then
    ok "B2-6 自锚定读取存在（install.sh 内嵌启动器 / latest / sdk）"
else
    bad "B2-6 自锚定读取缺失（解析链退化为兜底根，将误建幽灵根）:${_anchor_missing}"
fi

cat > "$TMP/homelib.sh" <<'EOS'
log_warn() { printf '[WARN] %s\n' "$1" >&2; }
EOS
extract_fn "$INSTALL" normalize_home       "$TMP/fn_nh"
extract_fn "$INSTALL" resolve_link_chain    "$TMP/fn_rlc"
extract_fn "$INSTALL" is_install_home       "$TMP/fn_iih"
extract_fn "$INSTALL" discover_install_home "$TMP/fn_dih"
cat "$TMP/homelib.sh" "$TMP/fn_nh" "$TMP/fn_rlc" "$TMP/fn_iih" "$TMP/fn_dih" \
    > "$TMP/homelib_full.sh"

_CORE_PATH="/usr/bin:/bin"
_mkroot() { # <dir> [version] —— 造一个含 install.env + bin/airy_cli 的安装根
    mkdir -p "$1/bin" "$1/config"
    printf 'AIRY_HOME=%s\nAIRY_VERSION=%s\n' "$1" "${2:-v0.1.16}" \
        > "$1/config/install.env"
    : > "$1/bin/airy_cli"; chmod +x "$1/bin/airy_cli"
    : > "$1/bin/airymaxrt"; chmod +x "$1/bin/airymaxrt"
}
_DIH_SCRIPT='. "$DIHLIB"; discover_install_home'

mkdir -p "$TMP/b2/home"
_mkroot "$TMP/b2/root1"
_out="$(env -i HOME="$TMP/b2/home" PATH="$_CORE_PATH" \
        DIHLIB="$TMP/homelib_full.sh" AIRY_HOME="$TMP/b2/root1" \
        sh -c "$_DIH_SCRIPT" plain.sh 2>/dev/null)"
if [ "$_out" = "$TMP/b2/root1" ]; then
    ok "B2-1 AIRY_HOME 指向既有根 → 复用该根"
else
    bad "B2-1 AIRY_HOME 有效根未被复用（out=${_out:-<空>}）"
fi

_err="$TMP/b2/err2"
_out="$(env -i HOME="$TMP/b2/home" PATH="$_CORE_PATH" \
        DIHLIB="$TMP/homelib_full.sh" AIRY_HOME="$TMP/b2/nonexistent" \
        sh -c "$_DIH_SCRIPT" plain.sh 2>"$_err")"
if [ -z "$_out" ] && grep -q '已忽略环境变量' "$_err"; then
    ok "B2-2 AIRY_HOME 指向无效目录 → 忽略 + 告警（不落幽灵根）"
else
    bad "B2-2 残留环境变量未拦截（out=${_out:-<空>}）"
fi

_mkroot "$TMP/b2/root3"
mkdir -p "$TMP/b2/link3" "$TMP/b2/other3"
ln -s "$TMP/b2/root3/bin/airymaxrt" "$TMP/b2/link3/airymaxrt"
_out="$(env -i HOME="$TMP/b2/home" PATH="$TMP/b2/link3:$_CORE_PATH" \
        DIHLIB="$TMP/homelib_full.sh" \
        sh -c "$_DIH_SCRIPT" "$TMP/b2/other3/tool.sh" 2>/dev/null)"
# discover_install_home 沿符号链 cd -P 解析，输出物理路径（macOS /var→/private/var）；
# 期望侧同样物理化归一后再比较，判据本意是「同一根」而非字面同串。
_root3_phys="$(cd -P "$TMP/b2/root3" 2>/dev/null && pwd)"
if [ "$_out" = "$_root3_phys" ]; then
    ok "B2-3 PATH 符号链命中既有根 → 复用（跨前缀重装不再另建一套）"
else
    bad "B2-3 PATH 符号链未复用（out=${_out:-<空>}）"
fi

_mkroot "$TMP/b2/home/.airymaxrt"
_out="$(env -i HOME="$TMP/b2/home" PATH="$_CORE_PATH" \
        DIHLIB="$TMP/homelib_full.sh" \
        sh -c "$_DIH_SCRIPT" tool 2>/dev/null)"
if [ -z "$_out" ]; then
    ok "B2-4 \$HOME/.airymaxrt 存在也不被跨根候选命中（幽灵根劫持已断）"
else
    bad "B2-4 仍被跨根候选命中: $_out"
fi

_mkroot "$TMP/b2/root5"
_out="$(env -i HOME="$TMP/b2/home" PATH="$_CORE_PATH" \
        DIHLIB="$TMP/homelib_full.sh" \
        sh -c "$_DIH_SCRIPT" "$TMP/b2/root5/bin/agentrt-bootstrap.sh" 2>/dev/null)"
if [ "$_out" = "$TMP/b2/root5" ]; then
    ok "B2-5 安装副本 bin/ 内启动 → 自锚定到副本根"
else
    bad "B2-5 自锚定失败（out=${_out:-<空>}）"
fi

section "C" "9.3/I-02② detect_arch 20 例平台矩阵仿真（stub 注入 uname/bits/loader）"

extract_fn "$INSTALL" _uspace_bits       "$TMP/fn_bits"
extract_fn "$INSTALL" _loader_exists     "$TMP/fn_loader"
extract_fn "$INSTALL" _arch_warn_unknown "$TMP/fn_warn"
extract_fn "$INSTALL" detect_arch        "$TMP/fn_detect"
cat "$TMP/fn_bits" "$TMP/fn_loader" "$TMP/fn_warn" "$TMP/fn_detect" > "$TMP/archlib.sh"
cat >> "$TMP/archlib.sh" <<'GA_STUB'
_uspace_bits()   { printf '%s' "${GA_BITS:-}"; }
_loader_exists() { [ "${GA_LOADER:-}" = "$1" ]; }
GA_STUB
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "${GA_UNAME:-}"\n' > "$TMP/bin/uname"
chmod +x "$TMP/bin/uname"

arch_one() { # <machine> <bits> <loader> <expected>
    got=$(GA_UNAME="$1" GA_BITS="$2" GA_LOADER="$3" \
          PATH="$TMP/bin:$PATH" \
          bash -c ". '$TMP/archlib.sh'; detect_arch" 2>/dev/null)
    [ "$got" = "$4" ]
}

arch_fail=0
arch_n=0
while IFS='|' read -r _m _b _l _e; do
    [ -z "$_m" ] && continue
    [ "$_b" = "-" ] && _b=""
    [ "$_l" = "-" ] && _l=""
    arch_n=$((arch_n+1))
    if arch_one "$_m" "$_b" "$_l" "$_e"; then :; else
        arch_fail=$((arch_fail+1))
        printf '    [arch] %s bits=%s loader=%s: got <%s> want <%s>\n' \
            "$_m" "$_b" "$_l" "${got:-}" "$_e"
    fi
done <<'GA_CASES'
x86_64|64|-|x86_64
x86_64|32|-|i686
x86_64|-|ld-linux-x86-64.so.2|x86_64
x86_64|-|ld-linux.so.2|i686
x86_64|-|-|i686
amd64|64|-|x86_64
i386|64|-|i686
i486|64|-|i686
i586|64|-|i686
x86|64|-|i686
aarch64|64|-|aarch64
aarch64|32|-|armv7l
aarch64|-|ld-linux-aarch64.so.1|aarch64
aarch64|-|ld-linux-armhf.so.3|armv7l
aarch64|-|-|aarch64
arm64|64|-|aarch64
armv7l|64|-|armv7l
armv6l|64|-|armv7l
armhf|64|-|armv7l
s390x|64|-|unknown
GA_CASES

if [ "$arch_fail" -eq 0 ]; then
    ok "C detect_arch 20 例平台矩阵仿真全通过（含 aarch64 32 位 → armv7l 陷阱、unknown 保守告警）"
else
    bad "C detect_arch 平台矩阵 $arch_fail/$arch_n 例失配（见上方明细）"
fi

section "D" "9.4/C-01 airy_cli 聊天路径单一实现（稳定问题：stream 遗留死码清除）"

# 0.1.21：旧同步入口 cli_chat.c 已移除，对话主路径经 gateway think.orchestrate / tool.*。
if grep -qE 'cli_gw_(call|json)\("tool\.' "$CLI/src/chat/cli_chat_tools.c" \
   && grep -q '"think\.orchestrate"' "$CLI/src/core/cli_orch.c"; then
    ok "D1 对话主路径统一经 gateway（think.orchestrate / tool.*）"
else
    bad "D1 对话主路径未走 gateway 单一实现"
fi

if [ ! -f "$CLI/src/chat/cli_chat_stream.c" ]; then
    ok "D2 cli_chat_stream.c 已删除"
else
    bad "D2 cli_chat_stream.c 复活（应删除，防双实现漂移）"
fi

if grep -rIqE 'cli_chat_stream_round|cli_chat_stream_cb|cli_chat_reasoning_cb|cli_stream_norm|cli_gw_stream|cli_gw_line_cb' "$CLI"; then
    bad "D3 死符号仍被引用（cli_chat_stream_round/stream_cb/reasoning_cb/stream_norm/gw_stream/gw_line_cb）"
else
    ok "D3 六个 stream 遗留死符号全仓零引用"
fi

if grep -rIq 'llm_svc_adapter_create' "$CLI"; then
    bad "D4 CLI 仍引用 llm_svc_adapter_create（旧 adapter 路径残留）"
else
    ok "D4 CLI 零 llm_svc_adapter_create（旧 adapter 解耦完成）"
fi

if [ ! -f "$CLI/src/chat/cli_chat.c" ] && [ ! -f "$CLI/src/chat/cli_chat_finalize.c" ]; then
    ok "D5 legacy 同步回复/收尾链已删除"
else
    bad "D5 legacy 同步回复/收尾链复活（应删除，防双实现漂移）"
fi

section "E" "9.6/S-01 TUI 命令历史环形裁剪（长对话问题：无界增长拖垮 TUI）"

# IS-14（P1-6）：旧 C 侧 src/tui 已退役，命令历史唯一的实现迁至 Rust TUI。
# 判据改为命中 Rust 侧 successor：input_history 上限 50 + 超限丢最老行。
_HIST_SRC="$TUI_SRC/src/app/input/mod.rs"
if [ -n "$TUI_SRC" ] \
   && grep -Fq 'self.input_history.len() > 50 {' "$_HIST_SRC" 2>/dev/null \
   && grep -Fq 'self.input_history.remove(0);' "$_HIST_SRC" 2>/dev/null; then
    ok "E1 Rust TUI 命令历史上限 50 + 丢最老行在位（IS-14 后旧 C TUI 已退役）"
else
    bad "E1 命令历史无界增长回归（Rust TUI input_history 上限/裁剪判据未命中）"
fi

section "F" "9.7/S-02 长任务可取消 + 超时可诊断（稳定问题：Ctrl+C 假死/超时黑箱）"

GW="$CLI/src/cmd/cli_gw.c"
GW_RPC="$CLI/src/net/cli_gw_rpc.c"
GW_INT="$CLI/include/cli_gw_int.h"
if grep -Fq '#define CLI_GW_EXCH_CANCELED' "$GW_INT" \
   && grep -Fq '#define CLI_GW_EXCH_TIMEOUT' "$GW_INT"; then
    ok "F1 交换状态码 CANCELED/TIMEOUT 常量在位（cli_gw_int.h 契约唯一）"
else
    bad "F1 CLI_GW_EXCH_CANCELED/TIMEOUT 常量缺失"
fi

_gw_cancel=$(grep -c 'if (g_cli_cancel)' "$GW" || true)
_gw_legs=$(grep -cE '^static int gw_rd_(win|posix)[(]' "$GW" || true)
if [ "${_gw_cancel:-0}" -ge 1 ] && [ "${_gw_legs:-0}" -ge 2 ] \
   && awk '/^static int gw_rx_loop[(]/,/^}/' "$GW" | grep -Fq 'if (g_cli_cancel)'; then
    ok "F2 交换双腿取消检查在位（单一接收环 + 双平台读腿）"
else
    bad "F2 取消检查结构不完整（接收环取消检查 $_gw_cancel 处 / 平台读腿 $_gw_legs 条）"
fi

if grep -q 'AIRY_ERR_CANCELED' "$GW_RPC"; then
    ok "F3 取消映射 AIRY_ERR_CANCELED 在位（诊断可区分取消/超时）"
else
    bad "F3 AIRY_ERR_CANCELED 映射缺失"
fi

section "G" "9.11/S-04 reasoning 无界累计封顶 + 日志轮转（长任务问题：内存/磁盘无界）"

if grep -Fq 'CLI_CHAT_REASONING_MAX_BYTES' "$CLI/include/cli_internal.h" \
   && grep -Fq 'AIRY_REASONING_LOG_MAX_BYTES' "$CLI/include/cli_internal.h"; then
    ok "G1 截断/轮转双常量在位（cli_internal.h）"
else
    bad "G1 CLI_CHAT_REASONING_MAX_BYTES / AIRY_REASONING_LOG_MAX_BYTES 常量缺失"
fi

if grep -q 'g_chat_reasoning_truncated' "$CLI/src/chat/cli_chat_usage.c"; then
    ok "G2 单回合截断标记在位（cli_chat_usage.c）"
else
    bad "G2 g_chat_reasoning_truncated 截断逻辑缺失"
fi

# 轮转的判据是「旧份被覆盖 + 覆盖动作原子」，不是「先删后改」这组实现
# 细节：W4 把改名收敛到平台原语后覆盖语义由 airy_file_rename 承担，原先的
# remove() 反而制造两侧皆缺的崩溃窗口。
if grep -q 'cli_reasoning_log_rotate' "$CLI/src/chat/cli_chat_history.c" \
   && grep -q 'airy_file_rename(' "$CLI/src/chat/cli_chat_history.c"; then
    ok "G3 日志轮转 cli_reasoning_log_rotate + 原子覆盖改名在位"
else
    bad "G3 思考链日志轮转缺失（磁盘无界回归）"
fi

section "H" "9.9/U-02~4 通道白名单三副本同集 + 保留通道文案 + 版本占位格式合法"

case "$(sdk_ready; echo $?)" in
    0)
        _h_ok=1
        for _f in "$INSTALL" "$LATEST_RT" "$SDK_AIRYMAXRT"; do
            grep -Fq 'in stable|rc|beta)' "$_f" || _h_ok=0
        done
        if [ "$_h_ok" -eq 1 ]; then
            ok "H1 三份脚本通道白名单 case 同集（stable|rc|beta，beta 为保留通道）"
        else
            bad "H1 三份脚本通道白名单不同集"
        fi
        ;;
    1)
        skip "H1 sdk 未检出，仅断言仓内两副本"
        _h_ok=1
        for _f in "$INSTALL" "$LATEST_RT"; do
            grep -Fq 'in stable|rc|beta)' "$_f" || _h_ok=0
        done
        if [ "$_h_ok" -eq 1 ]; then
            ok "H1(仓内) install.sh/latest 白名单 case 同集"
        else
            bad "H1(仓内) install.sh/latest 白名单不同集"
        fi
        ;;
    *)
        bad "H1 AIRY_GATE_SDK_AIRYMAXRT 显式指定但文件缺失: $SDK_AIRYMAXRT"
        ;;
esac

_h2=1
grep -Fq 'beta 为保留通道' "$INSTALL" || _h2=0
grep -Fq 'beta 为保留通道' "$INSTALL_PS1" || _h2=0
if [ -f "$SDK_AIRYMAXRT" ]; then
    grep -Fq 'beta 为保留通道' "$SDK_AIRYMAXRT" || _h2=0
fi
if [ "$_h2" -eq 1 ]; then
    ok "H2 beta 缺席时保留通道明确文案在位（U-03：可操作提示；bash/ps1/更新器三副本）"
else
    bad "H2 保留通道文案缺失（beta 403 时用户无指引）"
fi

if grep -Eq '^AIRY_VERSION="\$\{AIRY_VERSION:-v[0-9]+\.[0-9]+\.[0-9]+\}"$' "$INSTALL"; then
    ok "H3 版本占位格式合法（U-04：curl 管道形态兜底可解析；占位超前指针属 bump 窗口常态不断言相等）"
else
    bad "H3 版本占位行缺失或格式漂移"
fi

BETA_DECL="$ROOT/latest/manifest.beta.json"
_h4=1
[ -s "$BETA_DECL" ] || _h4=0
[ "$_h4" -eq 1 ] && { grep -Fq '"channel": "beta"' "$BETA_DECL" || _h4=0; }
[ "$_h4" -eq 1 ] && { grep -Fq '"state": "reserved"' "$BETA_DECL" || _h4=0; }
[ "$_h4" -eq 1 ] && { grep -Fq '"latest": ""' "$BETA_DECL" || _h4=0; }
[ "$_h4" -eq 1 ] && { [ -s "$BETA_DECL.asc" ] || _h4=0; }
if [ "$_h4" -eq 1 ]; then
    ok "H4 保留通道声明 manifest 在位（beta state=reserved + 空指针 + 已签名）"
else
    bad "H4 latest/manifest.beta.json 缺失/字段漂移/未签名（通道选择将退回 404 猜测）"
fi

_h5=1
grep -Fq 'state=reserved' "$INSTALL"     || _h5=0
grep -Fq 'state=reserved' "$INSTALL_PS1" || _h5=0
if [ -f "$SDK_AIRYMAXRT" ]; then
    grep -Fq 'state=reserved' "$SDK_AIRYMAXRT" || _h5=0
fi
if [ "$_h5" -eq 1 ]; then
    ok "H5 消费端保留通道 fail-closed 门禁在位（install.sh / install.ps1 / 更新器）"
else
    bad "H5 消费端缺 state=reserved 门禁（保留通道将被静默源码构建）"
fi

section "I" "9.10/I-03 架构白名单精确串 + 已出品位宽宣发一致性 + 源码构建指引"

# 0.1.20 起 riscv64 进入官方预编译面（linux-riscv-64），白名单必须随之扩展；
# 32 位 RISC-V 目标 ABI（ilp32/lp64）尚未定案，安装器与宣发面一律不承诺。
if grep -Fq 'SUPPORTED_ARCHS="x86_64 aarch64 i686 armv7l riscv64"' "$INSTALL"; then
    ok "I1 SUPPORTED_ARCHS 白名单精确串在位（含 riscv64）"
else
    bad "I1 SUPPORTED_ARCHS 白名单漂移（应含 riscv64）"
fi

_i2=0
for _mf in "$ROOT/latest/manifest.stable.json" "$ROOT/latest/manifest.rc.json" \
           "$ROOT/latest/manifest.beta.json"; do
    if [ -f "$_mf" ] && grep -riEq 'riscv[-_]?32' "$_mf"; then
        _i2=1
    fi
done
if [ "$_i2" -eq 0 ]; then
    ok "I2 latest/ 三 manifest 不宣发 riscv32（未出品位宽）"
else
    bad "I2 latest/ manifest 出现 riscv32 表述（该位宽无制品）"
fi

_i3=0
for _rd in "$ROOT/README.md" "$ROOT/README_zh.md"; do
    if [ -f "$_rd" ]; then
        grep -riEq 'riscv-64|riscv64' "$_rd" || _i3=1
        grep -riEq 'riscv[-_]?32' "$_rd" && _i3=1
    fi
done
if [ "$_i3" -eq 0 ]; then
    ok "I3 README 双语立档 riscv-64 且不承诺 riscv32"
else
    bad "I3 README 平台表述与出厂面不一致（缺 riscv-64 或承诺 riscv32）"
fi

case "$(sdk_ready; echo $?)" in
    0)
        if grep -Fq 'AIRY_MODE=source' "$SDK_AIRYMAXRT"; then
            ok "I4 sdk 更新器 riscv → AIRY_MODE=source 源码构建指引在位"
        else
            bad "I4 sdk 更新器缺 riscv 源码构建指引"
        fi
        ;;
    1) skip "I4 sdk 未检出，riscv 源码指引跳过" ;;
    *) bad "I4 AIRY_GATE_SDK_AIRYMAXRT 显式指定但文件缺失: $SDK_AIRYMAXRT" ;;
esac

section "J" "9.1/U-01 → §12.12（乙）修订：更新器发布面收敛（唯一事实源=release 附件）"

# 原 U-01 判据要求 detect_pending_release 经仓库 API 列举 tag 探测指针窗口，
# 与 §12.12 裁定冲突（更新面禁止第二事实源）。裁定后语义：latest manifest
# 即真值，发布窗口由流水线末位翻转指针消除；J1 改为断言更新面收敛。
case "$(sdk_ready; echo $?)" in
    0)
        if ! grep -Eq 'api\.atomgit\.com|fetch_repo_file' "$SDK_AIRYMAXRT" \
           && grep -Fq 'fetch_release_asset() {' "$SDK_AIRYMAXRT" \
           && grep -Fq 'manifest_field() {' "$SDK_AIRYMAXRT" \
           && grep -Fq 'fetch_release_asset "manifest.${CHANNEL}.json" ' "$SDK_AIRYMAXRT"; then
            ok "J1 更新器零 API 直读，附件通道 + 平台作用域 manifest 解析全链在位"
        else
            bad "J1 更新器发布面收敛破裂（API 直读残留或附件/解析函数缺失）"
        fi
        ;;
    1) skip "J1 sdk 未检出，更新器判据跳过" ;;
    *) bad "J1 AIRY_GATE_SDK_AIRYMAXRT 显式指定但文件缺失: $SDK_AIRYMAXRT" ;;
esac

section "K" "（可选）发布侧 publish-release.sh 白名单契约"

# 取料落点：CI 的 tools 腿在 $ROOT/_tools，本地开发树在 $ROOT/../../tools。
PUBLISH=""
for _c in "$ROOT/_tools/scripts/ci/release/publish-release.sh" \
          "$ROOT/../../tools/scripts/ci/release/publish-release.sh"; do
    [ -f "$_c" ] && { PUBLISH="$_c"; break; }
done
if [ -f "$PUBLISH" ]; then
    if grep -Fq '"linux-x86-64"' "$PUBLISH" && grep -Fq '"linux-arm-64"' "$PUBLISH"; then
        ok "K1 发布侧 target 归一映射含 linux-x86-64/linux-arm-64（与安装侧白名单契约对齐）"
    else
        bad "K1 发布侧归一映射缺 linux 主干 target（安装/发布契约破裂）"
    fi
else
    skip "K1 hub tools 仓未检出，发布侧契约判据无法执行"
fi

if [ -f "$PUBLISH" ]; then
    if grep -Fq 'emit_channel_declarations() {' "$PUBLISH" \
       && grep -Fq 'emit_channel_declarations "$LATEST_DIR" "$CHANNEL"' "$PUBLISH" \
       && grep -Fq '"state": "reserved"' "$PUBLISH" \
       && grep -Fq '"state": "active"' "$PUBLISH"; then
        ok "K2 发布侧保留通道声明链在位（emit_channel_declarations + state=active/reserved）"
    else
        bad "K2 发布侧保留通道声明链破裂（latest/ 通道 manifest 不全，客户端退回 404 猜测）"
    fi
    if grep -Fq 'SKIP_SIGN' "$PUBLISH" && grep -Fq '跳过保留通道声明 manifest' "$PUBLISH"; then
        ok "K3 无有效签名时不假签声明（SKIP_SIGN/SKIP_GPG 宁缺不假签）"
    else
        bad "K3 声明 manifest 缺签名保护（假签名将被客户端误读为签名篡改）"
    fi
else
    skip "K2/K3 hub tools 仓未检出，发布侧契约判据无法执行"
fi

section "L" "R-5 provider 默认超时 < 网关 LLM 转发背压（连不上网络：精确诊断先于网关返回）"

# B16-S3 c3：PROVIDER_DEFAULT_TIMEOUT_SEC 自 provider.c（已删）迁至 registry.c
# 0.1.20 §13.17.45 批次七：providers 子树迁出 llm_d，成为独立机制格。
PROVIDER_C="$ROOT/daemons/providers/src/core/registry.c"
LLM_METHODS="$ROOT/daemons/llm_d/src/rpc/methods.c"
GW_INTERNAL="$(DISPATCH_FACE include/gateway_dispatch_internal.h)"
# 0.1.21 C-21：超时不再各写字面量，统一由预算树档位表给出（provider ≤ server
# ≤ client）。门禁以预算树为唯一取料点，再校验两个调用点确实取对应层，
# 避免「档位表自洽、运行态另一套值」的空洞通过。
BUDGET_C="$ROOT/commons/utils/config_unified/airy_budget.c"

_gate_define() { # <file> <macro>  → 打印宏字面量（无则空）
    sed -n "s/^#define $2[[:space:]]*\([0-9][0-9.]*\).*/\1/p" "$1" | head -1
}

_budget_ms() { # <档位名> <列 1=client 2=server 3=provider 4=tool> → 毫秒（无则空）
    [ -f "$BUDGET_C" ] || return 0
    awk -v p="$1" -v c="$2" '
        index($0, "{\"" p "\",") {
            line = $0
            gsub(/[^0-9 \t]/, " ", line)
            n = split(line, f, /[[:space:]]+/)
            j = 0
            for (k = 1; k <= n; k++)
                if (f[k] != "") v[++j] = f[k]
            if (j >= c) print v[c]
            exit
        }' "$BUDGET_C"
}

_gw_ms="$(_budget_ms default 2)"
_prov_ms="$(_budget_ms default 3)"
_retries="$(_gate_define "$LLM_METHODS" LLM_MAX_RETRIES)"
_fast_ms="$(_gate_define "$LLM_METHODS" LLM_RETRY_FAST_FAIL_MS)"

_gw_uses_srv=0
grep -Eq '^#define GATEWAY_DISPATCH_LLM_DEFAULT_TIMEOUT_MS[[:space:]]+\(\(int\)airy_budget_ms\(AIRY_BUDGET_SERVER\)\)' \
    "$GW_INTERNAL" && _gw_uses_srv=1
_prov_uses_prv=0
grep -Fq 'airy_budget_ms(AIRY_BUDGET_PROVIDER)' "$PROVIDER_C" && _prov_uses_prv=1

# 派发面 gateway-dispatch 的宏取层校验：文件缺席视为取料链断裂（fail-closed），
# 缺料即判红，不得静默降级。
if [ ! -f "$GW_INTERNAL" ]; then
    bad "L1 派发面 gateway_dispatch_internal.h 未检出（取料链断裂，无法校验预算树取层）"
elif [ -z "$_gw_ms" ] || [ -z "$_prov_ms" ] \
   || [ "$_gw_uses_srv" -ne 1 ] || [ "$_prov_uses_prv" -ne 1 ]; then
    bad "L1 预算树取料链断裂（server=${_gw_ms:-<空>}ms provider=${_prov_ms:-<空>}ms gw取server层=$_gw_uses_srv provider取provider层=${_prov_uses_prv}）"
elif awk -v t="$_prov_ms" -v g="$_gw_ms" 'BEGIN { exit !(t < g) }'; then
    ok "L1 provider 层 ${_prov_ms}ms < server 层 ${_gw_ms}ms（单次失败诊断先于网关返回）"
else
    bad "L1 provider 层 ${_prov_ms}ms 未小于 server 层 ${_gw_ms}ms（诊断会被网关超时吞掉）"
fi

if grep -Fq ': 120.0' "$PROVIDER_C"; then
    bad "L2 provider 默认超时仍写死 120.0s（超过网关背压，超时倒挂回归）"
else
    ok "L2 provider 默认超时无 120.0s 硬编码残留（统一走预算树 provider 层）"
fi

if [ -n "$_gw_ms" ] && [ -n "$_prov_ms" ] && [ -n "$_retries" ] && [ -n "$_fast_ms" ] \
   && grep -Fq 'LLM_RETRY_FAST_FAIL_MS' "$LLM_METHODS"; then
    if awk -v t="$_prov_ms" -v r="$_retries" -v f="$_fast_ms" -v g="$_gw_ms" \
         'BEGIN { exit !(r * f + t < g) }'; then
        ok "L3 重试最坏总耗时 ${_retries}×${_fast_ms}ms+${_prov_ms}ms < server 层 ${_gw_ms}ms"
    else
        bad "L3 重试最坏总耗时越过网关背压（${_retries}×${_fast_ms}ms+${_prov_ms}ms ≥ ${_gw_ms}ms）"
    fi
else
    bad "L3 缺 LLM_MAX_RETRIES / LLM_RETRY_FAST_FAIL_MS 或其使用点（重试预算护栏缺失）"
fi

section "M" "R-6 工具授权面 ⊇ MCP 暴露面（双 Schema 解析防回归）"

PDP_RULE_C="$ROOT/cupolas/src/permission/permission_rule.c"
# §254a：cupolas 叶子仓挂点迁出核心树至 products 装配仓，伞仓布局下源位于
# agentrt 同级 products/cupolas；CI 取料落点为 agent-workload/products（与
# GW_DISPATCH 三候选同构，禁止单点布局分歧）。全部缺失时保留本仓悬空路径 →
# 下述 grep fail-closed 判红，符合门禁语义。
for _pdp_cand in "$ROOT/cupolas/src/permission/permission_rule.c" \
                 "$ROOT/../products/cupolas/src/permission/permission_rule.c" \
                 "$ROOT/agent-workload/products/cupolas/src/permission/permission_rule.c"; do
    if [ -f "$_pdp_cand" ]; then PDP_RULE_C="$_pdp_cand"; break; fi
done
MCP_BUILTIN="$ROOT/daemons/tool_d/src/rpc/service_builtin.c"
GW_BACKEND="$(DISPATCH_FACE src/gateway_dispatch_backend.c)"

if grep -Fq 'cupolas_permission_rule_resource' "$PDP_RULE_C" \
   && grep -Fq 'cupolas_permission_rule_allow' "$PDP_RULE_C" \
   && grep -Fq 'yaml_get(entry, "tool")' "$PDP_RULE_C" \
   && grep -Fq 'yaml_get(entry, "effect")' "$PDP_RULE_C"; then
    ok "M1 PDP 解析器兼容 ACL Schema（resource←tool / allow←effect），双 Schema 冲突已修"
else
    bad "M1 permission_rule.c 缺 tool→resource / effect→allow 别名（双 Schema 冲突回归，/mcp 工具将被 fail-closed 全拒）"
fi

if grep -Fq 'gateway_dispatch_acl_check_tool' "$GW_BACKEND"; then
    ok "M2 网关工具执行路径经 PEP 判定（gateway_dispatch_acl_check_tool）"
else
    bad "M2 gateway 工具执行路径未接入 PEP（gateway_dispatch_acl_check_tool 缺失，权限判定旁路）"
fi

if [ ! -f "$MCP_BUILTIN" ]; then
    bad "M3 缺失 MCP 工具 SSoT: $MCP_BUILTIN"
else
    _mcp_tools="$TMP/mcp_tools.txt"
    # The builtin tool id set is the data-ified capability grid, whose SSoT is
    # one BTOOL("id", ...) row per tool. Extract the leading id literal of each
    # row (ids always sit on the BTOOL( line even when the row wraps).
    sed -n 's/^[[:space:]]*BTOOL("\([^"]*\)".*/\1/p' "$MCP_BUILTIN" > "$_mcp_tools"
    _mcp_n="$(wc -l < "$_mcp_tools" | tr -d ' ')"

    PERM_TMPL=""
    _tools_root="${AIRY_GATE_TOOLS_ROOT:-}"
    for _cand in "${_tools_root:+$_tools_root/scripts/ops/templates/permission_rules.yaml}" \
                 "$ROOT/_tools/scripts/ops/templates/permission_rules.yaml" \
                 "$ROOT/../../tools/scripts/ops/templates/permission_rules.yaml"; do
        if [ -n "$_cand" ] && [ -f "$_cand" ]; then PERM_TMPL="$_cand"; break; fi
    done

    if [ "$_mcp_n" -lt 15 ]; then
        bad "M3 /mcp 暴露工具数 $_mcp_n < 15（内置工具集被删减）"
    elif [ -z "$PERM_TMPL" ]; then
        if [ -n "$_tools_root" ]; then
            bad "M3 AIRY_GATE_TOOLS_ROOT 显式指定但模板缺失（${AIRY_GATE_TOOLS_ROOT}）"
        else
            skip "M3 未取到 tools 仓 permission_rules.yaml（本地无 tools 仓）；CI 侧由取料 step fail-closed 兜底"
        fi
    else
        _ext_tools="$TMP/ext_tools.txt"
        awk '
            $1 == "-" && $2 == "agent:" { a = $3; gsub(/"/, "", a); next }
            $1 == "tool:" { t = $2; gsub(/"/, "", t); if (a == "external") print t }
        ' "$PERM_TMPL" > "$_ext_tools"
        # v1.5.2 / P0-6：external 只放行只读与纯计算工具；写盘/执行类必须
        # 默认拒绝。旧判据「external 授权集 ⊇ 暴露集」会把显式 allow 写/执行
        # 当作合规（正是 fs_edit 旁路 gw_acl 默认 deny 的成因），故拆分：
        # 只读工具缺授权判红，写/执行工具出现授权也判红。
        _deny_tools="fs_write fs_edit fs_delete shell_run git_exec git_apply tool_create priv_exec"
        _miss=0
        _leak=0
        while IFS= read -r _t; do
            [ -n "$_t" ] || continue
            case " ${_deny_tools} " in
                *" ${_t} "*)
                    if grep -qxF "$_t" "$_ext_tools"; then
                        bad "M3 external 越权授予写/执行工具: ${_t}（P0-6 要求默认拒绝）"
                        _leak=1
                    fi
                    ;;
                *)
                    grep -qxF "$_t" "$_ext_tools" \
                        || { bad "M3 external 缺只读工具授权: ${_t}"; _miss=1; }
                    ;;
            esac
        done < "$_mcp_tools"
        if [ "$_miss" -eq 0 ] && [ "$_leak" -eq 0 ]; then
            ok "M3 external 授权集 = 只读子集（$_mcp_n 个工具：${_deny_tools} 八类写/执行默认拒绝）"
        fi

        _capmiss=0
        for _cap in cap:agent.run cap:agent.control; do
            grep -qxF "$_cap" "$_ext_tools" \
                || { bad "M4 external 缺高敏能力授权: $_cap"; _capmiss=1; }
        done
        [ "$_capmiss" -eq 0 ] \
            && ok "M4 external 保有 cap:agent.run / cap:agent.control（T-11b 网关高敏入口授权）"
    fi
fi

section "N" "B3 南向 A-IPC 客户端面归一（gateway/src AF_UNIX 白名单）"

_aipc_face="$ROOT/gateway/src/gateway/aipc/gateway_aipc_client.c"
if [ ! -f "$_aipc_face" ]; then
    bad "N1 缺失南向统一客户端面: gateway/src/gateway/aipc/gateway_aipc_client.c（客户端面被删除）"
else
    _aipc_offenders="$(grep -rl 'socket(AF_UNIX' "$ROOT/gateway/src" --include='*.c' \
        | grep -v 'gateway_aipc_client.c' || true)"
    if [ -z "$_aipc_offenders" ]; then
        ok "N2 AF_UNIX socket 创建仅存在于统一客户端面 gateway_aipc_client.c（四处手搓点未再生）"
    else
        bad "N2 gateway/src 出现统一客户端面之外的手搓 AF_UNIX socket: $(echo "$_aipc_offenders" | tr '\n' ' ')"
    fi
    for _sym in gw_aipc_call gw_aipc_stream gw_aipc_subscribe; do
        grep -Fq "$_sym" "$_aipc_face" \
            || bad "N3 统一客户端面缺入口 ${_sym}（客户端面 API 面被削）"
    done
    grep -Fq 'gw_aipc_call' "$(DISPATCH_FACE src/gateway_dispatch_forward.c)" \
        && ok "N3 gateway_dispatch_svc_call 转调统一客户端面（gw_aipc_call）" \
        || bad "N3 gateway_dispatch_svc_call 未转调 gw_aipc_call（第二套传输实现回归）"
fi

section "P" "B4 构建收口（corekern include 面 + CLI 零内核机制）"

_whitelist="$ROOT/cmake/link-whitelist.txt"

# link-whitelist.txt 为 B4 的判据输入，随仓入库：缺失即判红，不再降级跳过。
if [ ! -f "$_whitelist" ]; then
    bad "P1 link-whitelist.txt 缺失（判据输入，fail-closed）"
else
_p1_line="$(grep -E '^airy_cli:' "$_whitelist" || true)"
if [ -z "$_p1_line" ]; then
    bad "P1 link-whitelist.txt 缺 airy_cli 登记（白名单被削）"
elif echo "$_p1_line" | grep -q 'airy_atoms'; then
    bad "P1 airy_cli 允许集含 airy_atoms（CLI 进程内微核心违规再生）"
else
    ok "P1 airy_cli 允许集不含 airy_atoms（进程内微核心收回固化）"
fi
fi

_p2_hits="$(grep -n 'atoms/corekern/include' "$ROOT/CMakeLists.txt" \
    | grep -v 'AIRY_COREKERN_INCLUDE_DIR\|corekern 头不再全局注入' || true)"
if [ -z "$_p2_hits" ]; then
    ok "P2 根 CMakeLists 全局面无 atoms/corekern/include 注入（B4 收口保持）"
else
    bad "P2 根 CMakeLists 全局面重现 corekern include 注入: $_p2_hits"
fi

_p3_hdr="$(grep -rnE '^[[:space:]]*#[[:space:]]*include[[:space:]]*[<"]' \
    "$ROOT/tools/airy_cli/src" "$ROOT/tools/airy_cli/include" \
    --include='*.c' --include='*.h' 2>/dev/null \
    | grep -E '[<"](airy_rt|task|mem|ipc|airy_time|export|error)\.h[>"]|corekern/' || true)"
_p3_cmake="$(grep -n 'corekern/include' "$ROOT/tools/airy_cli/CMakeLists.txt" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
if [ -z "$_p3_hdr" ] && [ -z "$_p3_cmake" ]; then
    ok "P3 CLI 源树与构建文件零 corekern 引用（include 面收口保持）"
else
    [ -n "$_p3_hdr" ] && bad "P3 CLI 源树出现 corekern 头引用: $(echo "$_p3_hdr" | tr '\n' ' ')"
    [ -n "$_p3_cmake" ] && bad "P3 CLI 构建文件出现 corekern 路径: $_p3_cmake"
fi

_cli_bin=""
if [ -n "${AIRY_GATE_BUILD_DIR:-}" ]; then
    for _cand in \
        "$AIRY_GATE_BUILD_DIR/tools/airy_cli/airy_cli" \
        "$AIRY_GATE_BUILD_DIR/bin/airy_cli"; do
        if [ -f "$_cand" ] && [ -x "$_cand" ]; then _cli_bin="$_cand"; break; fi
    done
fi
if [ -z "$_cli_bin" ]; then
    if [ -n "${AIRY_GATE_BUILD_DIR:-}" ]; then
        bad "P4 构建树指定但 airy_cli 产物缺失: ${AIRY_GATE_BUILD_DIR}（构建契约破坏）"
    else
        skip "P4 未收到 AIRY_GATE_BUILD_DIR，跳过产物断言（ctest 注入兜底）"
    fi
else
    _cli_syms="$(nm "$_cli_bin" 2>/dev/null | awk '{print $3}' \
        | grep -E '^(airy_init|airy_shutdown)$|^airy_oom_|^airy_persist_' || true)"
    if [ -z "$_cli_syms" ]; then
        ok "P4 airy_cli 产物零内核机制符号（$(basename "$_cli_bin")）"
    else
        bad "P4 airy_cli 产物出现内核机制符号: $(echo "$_cli_syms" | tr '\n' ' ')"
    fi
fi

# P5 全量链接新鲜校验：构建期门禁消费 configure 期 links.txt 快照，增量
# 构建不重 configure 时存在吃过期快照的 fail-open 窗口——此处对构建树
# 重 configure 刷新快照，再对全部目标跑全量 depgraph 校验收窄该窗口。
if [ -n "${AIRY_GATE_BUILD_DIR:-}" ]; then
    _depgraph="$AIRY_GATE_BUILD_DIR/tools/airy_depgraph/airy_depgraph"
    if [ ! -x "$_depgraph" ]; then
        bad "P5 构建树 depgraph 工具缺失: ${_depgraph}（构建契约破坏）"
    elif ! command -v cmake >/dev/null 2>&1; then
        bad "P5 构建树已指定但 cmake 不可用（门禁快照无法刷新）"
    else
        cmake -S "$ROOT" -B "$AIRY_GATE_BUILD_DIR" >/dev/null 2>&1 \
            || bad "P5 重 configure 刷新 linkgate 快照失败: ${AIRY_GATE_BUILD_DIR}"
        _viol=""
        for _t in $(grep -vE '^[[:space:]]*(#|$)' "$_whitelist" | sed 's/:.*//'); do
            [ -f "$AIRY_GATE_BUILD_DIR/linkgate/$_t.links.txt" ] \
                || _viol="$_viol $_t(缺门禁快照)"
        done
        for _lf in "$AIRY_GATE_BUILD_DIR"/linkgate/*.links.txt; do
            [ -f "$_lf" ] || continue
            "$_depgraph" --links "$_whitelist" --actual "$_lf" \
                || _viol="$_viol $(basename "$_lf" .links.txt)"
        done
        if [ -z "$_viol" ]; then
            ok "P5 全量链接门禁新鲜校验通过（快照刷新后零违规）"
        else
            bad "P5 全量链接门禁违规（越权/缺登记/缺快照）:$_viol"
        fi
    fi
else
    skip "P5 未收到 AIRY_GATE_BUILD_DIR，跳过全量链接新鲜校验（构建期门禁为主判据）"
fi

section "Q" "B6 gateway 零编排（退役 SSE 编排死代码物理移除）"

_q1_dead=""
for _f in \
    "$ROOT/gateway/src/gateway/gateway_sse_tool.c" \
    "$ROOT/gateway/src/gateway/gateway_sse_frame.c" \
    "$ROOT/gateway/src/gateway/gateway_sse_stream.c" \
    "$ROOT/gateway/src/gateway/gateway_sse_memory.c" \
    "$ROOT/gateway/tests/test_sse_stream.c" \
    "$ROOT/gateway/tests/test_sse_utf8.c"; do
    [ -e "$_f" ] && _q1_dead="$_q1_dead $(basename "$_f")"
done
if [ -z "$_q1_dead" ]; then
    ok "Q1 退役 SSE 编排死模块与单测零残留"
else
    bad "Q1 退役 SSE 编排死模块再生:$_q1_dead"
fi

_q2_hits="$(grep -rnE 'GW_SSE_MAX_TOOL_LOOPS|GW_SSE_TOOL_LIMIT_MSG|GW_SSE_TEXT_CHUNK|GW_SSE_SUMMARY_MAX|GW_SSE_TOOL_FEEDBACK_MAX|gw_sse_phase_t|EXEC_TOOLS' \
    "$ROOT/gateway/src" --include='*.c' --include='*.h' 2>/dev/null \
    | grep -vE ':[0-9]+:[[:space:]]*(\*|/\*|//)' || true)"
if [ -z "$_q2_hits" ]; then
    ok "Q2 gateway/src 零编排常量与相位（EXEC_TOOLS 等未再生）"
else
    bad "Q2 gateway/src 重现编排常量/相位: $(echo "$_q2_hits" | tr '\n' ' ')"
fi

_q3_hits="$(grep -rnE 'GW_SSE_CHAT_PATH|"/api/v1/chat/stream"' \
    "$ROOT/gateway/src" --include='*.c' --include='*.h' 2>/dev/null || true)"
if [ -z "$_q3_hits" ]; then
    ok "Q3 退役路由 /api/v1/chat/stream 未登记（宏与字面量均零残留）"
else
    bad "Q3 退役路由 /api/v1/chat/stream 再生: $(echo "$_q3_hits" | tr '\n' ' ')"
fi

_q4_missing=""
for _sym in gw_sse_send_json_error handle_run_stream_sse handle_hall_watch_sse; do
    grep -rq "$_sym" "$ROOT/gateway/src" --include='*.c' --include='*.h' 2>/dev/null \
        || _q4_missing="$_q4_missing $_sym"
done
if [ -z "$_q4_missing" ]; then
    ok "Q4 live 端点与共享助手仍在（run_stream/hall_watch/gw_sse_send_json_error）"
else
    bad "Q4 live 端点或共享助手缺失:$_q4_missing"
fi

section "R" "T4b 制品 platform-* 标记判定语义（跨版本更新误拒根因）+ 下载体积渲染"

extract_fn "$INSTALL" plat_markers    "$TMP/r_plat"
extract_fn "$INSTALL" arch_markers_ok "$TMP/r_amok"
extract_fn "$INSTALL" human_size      "$TMP/r_hsize"
cat "$TMP/r_plat" "$TMP/r_amok" "$TMP/r_hsize" > "$TMP/r_lib.sh"

mkdir -p "$TMP/r_cases"
r_mk() { # <name> <marker-path>...
    _n="$1"; shift
    _d="$TMP/r_build-$_n"
    rm -rf "$_d"; mkdir -p "$_d/agentrt-9.9.9/bin"
    : > "$_d/agentrt-9.9.9/bin/airymaxrt"
    for _p in "$@"; do
        mkdir -p "$_d/$(dirname "$_p")"; : > "$_d/$_p"
    done
    tar -czf "$TMP/r_cases/$_n.tar.gz" -C "$_d" . 2>/dev/null
    rm -rf "$_d"
}
r_mk root_x86      platform-x86-64
r_mk subdir_x86    agentrt-9.9.9/platform-x86-64
r_mk libname_arm   lib/libplatform-arm-64.so
r_mk wrong_arm     platform-arm-64
r_mk mixed         platform-arm-64 platform-x86-64
r_mk gen2_x64      platform-x64
r_mk riscv         platform-riscv-64
r_mk none

r_fail=0
r_n=0
r_chk() { # <case> <expect_rc> <arch> <expect_out>
    r_n=$((r_n+1))
    _rc=0
    _out="$(bash -c ". '$TMP/r_lib.sh'; arch_markers_ok '$TMP/r_cases/$1.tar.gz' '$3'")" || _rc=$?
    if [ "$_rc" = "$2" ] && [ "$_out" = "$4" ]; then :; else
        r_fail=$((r_fail+1))
        printf '    [marker] %s arch=%s: rc=%s want=%s out=<%s> want_out=<%s>\n' \
            "$1" "$3" "$_rc" "$2" "$_out" "$4"
    fi
}
r_chk root_x86    0 x86_64 ""
r_chk subdir_x86  0 x86_64 ""
r_chk mixed       0 x86_64 ""
r_chk gen2_x64    0 x86_64 ""
r_chk wrong_arm   0 aarch64 ""
r_chk libname_arm 0 x86_64 ""
r_chk none        0 x86_64 ""
r_chk wrong_arm   1 x86_64 "platform-arm-64"
r_chk riscv       1 x86_64 "platform-riscv-64"
r_chk root_x86    1 aarch64 "platform-x86-64"
r_chk mixed       1 riscv64 "platform-arm-64 platform-x86-64"
r_chk root_x86    1 mips "platform-x86-64"

r_hs_fail=0
r_hs() { # <bytes> <expect>
    _g="$(bash -c ". '$TMP/r_lib.sh'; human_size '$1'")"
    if [ "$_g" = "$2" ]; then :; else
        r_hs_fail=$((r_hs_fail+1))
        printf '    [size] human_size(%s)=<%s> want=<%s>\n' "$1" "$_g" "$2"
    fi
}
r_hs ""           未知
r_hs abc          未知
r_hs 0            0B
r_hs 512          512B
r_hs 1024         1KiB
r_hs 4096         4KiB
r_hs 1048576      1.0MiB
r_hs 37709685     35.9MiB

if [ "$r_fail" -eq 0 ] && [ "$r_hs_fail" -eq 0 ]; then
    ok "R T4b 标记判定 $r_n 例 + 体积渲染 8 例全通过（库名子串误判/子目录标记/任一命中/异架构拒绝/fail-closed）"
else
    bad "R T4b 标记判定失配 $r_fail/$r_n 例、体积渲染失配 $r_hs_fail/8 例（见上方明细）"
fi

section "S" "R1-c 执行体角色词汇表 SSoT（字面量零外泄 + 权威点唯一）"

# S1 豁免清单：SSoT 本体与结构性非角色用法（YAML 配置节键 / A2A 协议任务类型 / 报告 JSON 键）。
for _a in \
    commons/utils/cognition/agent_vocab.h \
    commons/utils/cognition/agent_vocab.c \
    atoms/coreloopthree/src/config/yaml_loader_parse.c \
    daemons/gateway_d/src/bootstrap/gw_boot.c \
    tools/airy_cli/src/cmd/cli_review.c; do
    printf '%s:\n' "$ROOT/$_a"
done > "$TMP/s_allow"

_s_hits="$(grep -rnE '"(product_manager|architect|backend|frontend|devops|security|tester|coding|data_engineer|reviewer|analyst)"' \
    "$ROOT/atoms" "$ROOT/daemons" "$ROOT/gateway" "$ROOT/tools" \
    --include='*.c' --include='*.h' 2>/dev/null \
    | grep -vE ':[0-9]+:[[:space:]]*(\*|/\*|//)' \
    | grep -v '/tests/' \
    | grep -vFf "$TMP/s_allow" || true)"
if [ -z "$_s_hits" ]; then
    ok "S1 角色字面量零外泄（仅 SSoT 与结构性非角色用法保留）"
else
    bad "S1 角色字面量外泄: $(echo "$_s_hits" | tr '\n' ' ')"
fi

_s2=""
[ -f "$ROOT/commons/utils/cognition/agent_vocab.c" ] || _s2="$_s2 权威实现缺失"
[ -e "$ROOT/daemons/common/src/svc/agent_vocab.c" ] && _s2="$_s2 daemons 侧重复实现"
grep -q 'agent_vocab_canonical' "$ROOT/commons/utils/cognition/agent_vocab.c" 2>/dev/null \
    || _s2="$_s2 归一化符号缺失"
# 0.1.21 S30-P0-4：大厅域整体退役，角色词表的授权/归一化边界消费者随之
# 消失。判据不再对已不存在的边界文件取字面证据，改为证明「单点实现、
# 无第二张表」这一仍然成立的结构事实。
_s2_dup="$(grep -rE '"(product_manager|architect|backend|frontend|devops|security|tester)"' \
    "$ROOT/atoms" --include='*.c' 2>/dev/null \
    | grep -vFf "$TMP/s_allow" || true)"
[ -n "$_s2_dup" ] && _s2="$_s2 atoms 侧重复角色表"
[ -e "$ROOT/daemons/common/include/agent_vocab.h" ] \
    && _s2="$_s2 兼容壳头复活（0.1.19 已拆除，裸名 include 须经 -I 直解 commons 权威）"
[ -e "$ROOT/daemons/common/include/platform.h" ] \
    && _s2="$_s2 平台重导出壳复活（施工线⑦已拆除，consumer 经 -I 直解 commons/platform）"
[ -e "$ROOT/daemons/common/include/compat.h" ] \
    && _s2="$_s2 兼容重导出壳复活（施工线⑦已拆除，consumer 应直引 commons/utils/compat）"
grep -q 'agent_vocab_resolve' "$ROOT/commons/utils/cognition/agent_vocab.c" 2>/dev/null \
    || _s2="$_s2 严格解析符号缺失"
if [ -z "$_s2" ]; then
    ok "S2 SSoT 权威点唯一（commons 实现 + 兼容壳头已拆除 [agent_vocab/platform/compat] + 角色表无第二副本 + 严格解析在位）"
else
    bad "S2 SSoT 结构异常:$_s2"
fi

section "T" "§8 交付防复发判据（DR-1 能力接线 / DR-4 失败可判读 / DR-5 码值契约 / DR-6 运行态门禁 / 判据6 命令面唯一）"

# 0.1.19：能力/命名空间/wire 策略唯一权威源为 gateway/.manifest，
# 注册表改由构建期生成；门禁经生成器查询面取证（不再 grep .c 字面量）。
GW_GEN="$ROOT/tools/codegen/gateway_gen.py"
GW_MANIFEST="$ROOT/gateway/.manifest"
dispatch_cap_row() {
    python3 "$GW_GEN" --manifest "$GW_MANIFEST" --dump-caps 2>/dev/null \
        | awk -F'\t' -v c="$1" '$1==c{print; exit}'
}
# 用户面调用取证面：CLI 直调 cli_gw_call，或经 0.1.19 §459 的 cJSON 参数面
# cli_gw_json，或经 CLI 内部 DAG 信封原语 dag_rpc（cli_dag_int.h 模块内契约，
# cli_dag.c 转发 method，语义等价于直调）。仅放宽“调用表达式形态”，不放宽
# “必须存在用户面调用”这一事实。
_cli_calls_cap() {
    grep -rqE "(cli_gw_call|cli_gw_json|dag_rpc)\(\"$1\"" "$CLI/src" 2>/dev/null && return 0
    # 命名空间级动态转发：第二参数为变量（非字面量）时，cli_rpc_print 在
    # 运行期拼装 ns.<用户输入>，由 CLI_COMMANDS 对用户公开（/agents spawn
    # 等），与字面量直调等价可达。字面量方法（如 think.lang_stats）不构成
    # 同命名空间其他能力的证据——只放宽转发形态，不放宽可达事实。
    grep -rqE "cli_rpc_print\(\"${1%%.*}\", *[A-Za-z_]" "$CLI/src" 2>/dev/null
}

# 面二：复合能力。部分能力不作为独立用户命令存在，但由上游用户面能力经
# 服务内部一跳承载；此时「用户面调用方」这一事实由上跳能力承担，而本能力
# 的消费方必须在服务侧有字面量取证。两证据缺一即断链，不因复合而放宽。
#   think.process：规划链自 0.1.19 起归 gateway task.submit，CLI 只发
#   task.submit_stream；agent_d 在执行 run 时按 socket + 方法名调用认知
#   引擎（agent_run_exec.c 的 run_rpc("think.sock", "process")），故取证 =
#   CLI 的 task.submit_stream + agent_d 的 socket/方法对。
#   llm.complete：对话主路径自 C-15 起经 task.submit 入 agent_d，由
#   agent_run_loop 在 llm.sock 上发 complete_stream；用户面调用方为 CLI
#   的 task.submit，服务面登记在 llm_d 方法表，故取证 = 三段齐全。
_dr1_composite() {
    case "$1" in
        think.process)
            grep -rqE '"think\.sock", *"process"' "$ROOT/daemons/agent_d/src" 2>/dev/null &&
                grep -rq 'task\.submit_stream' "$CLI/src" 2>/dev/null ;;
        llm.complete)
            grep -rq 'task\.submit' "$CLI/src" 2>/dev/null &&
                grep -rq 'airy_runtime_dir_socket("llm.sock")' "$ROOT/daemons/agent_d/src" 2>/dev/null &&
                grep -rq '"complete_stream"' "$ROOT/daemons/agent_d/src/run" 2>/dev/null &&
                grep -rqE 'X\("complete_stream"' "$ROOT/daemons/llm_d/include" 2>/dev/null ;;
        *) return 1 ;;
    esac
}

ERRS="$ROOT/commons/utils/error/error_codes.h"
ERRC="$ROOT/commons/utils/error/err_class.h"
# 可读名称面取证：错误目录表已从 handler.c 独立为静态单元（error_catalog.c），
# 判据按“目录单元集合”取证，不再绑定单一实现文件。
ERRDIR="$ROOT/commons/utils/error"
ERRN="$ERRDIR/handler.c"

_t1_n=0
_t1_bad=""
for _cap in $(grep -rhoE '(cli_gw_call|cli_gw_json|dag_rpc)\("[a-z_]+\.[a-z_0-9]+"' "$CLI/src" 2>/dev/null \
              | sed 's/.*("//' | tr -d '"' | sort -u); do
    _t1_n=$((_t1_n+1))
    [ -n "$(dispatch_cap_row "$_cap")" ] || _t1_bad="$_t1_bad $_cap"
done
if [ "$_t1_n" -gt 0 ] && [ -z "$_t1_bad" ]; then
    ok "T1 DR-1 用户面能力串全部登记于网关能力表（$_t1_n 项）"
else
    bad "T1 DR-1 用户面能力串未登记:${_t1_bad:- 无用户面能力串}"
fi

# EXC-T7(T2) 例外登记：CLI ⇄ TUI 的 JSON Lines 事件流位于「TUI 是 CLI 的渲染层」同层内部边界，
# 不构成跨层调用，A-IPC 铁律不适用于该边界；T6/T7 判据集据此取证，禁止按“A-IPC 全链统一”误判为违规。
_t2_n=0
_t2_bad=""
for _cap in llm.complete think.process think.lang_process think.lang_postprocess \
            think.lang_stats mem.get_stats mem.write mem.search \
            agent.spawn agent.invoke agent.health_check \
            sched.plan sched.absorb sched.dag_submit sched.dag_status \
            sched.dag_list sched.dag_cancel tool.execute; do
    _t2_n=$((_t2_n+1))
    _line="$(dispatch_cap_row "$_cap")"
    if [ -z "$_line" ]; then _t2_bad="$_t2_bad $_cap(无网关登记)"; continue; fi
    _ns="$(printf '%s' "$_line" | cut -f2)"
    _m="$(printf '%s' "$_line" | cut -f3)"
    # 服务面方法表 S74 起归位声明面（svc_<d>_d.h SVC_<D>_METHODS 清单，b5ab7f5），
    # 注册字面量在 include/ 声明面与 src/ 实现面两处均合法，扫描面随归位同步扩为二者。
    grep -rq "\"$_m\"" "$ROOT/daemons/${_ns}_d/src" "$ROOT/daemons/${_ns}_d/include" 2>/dev/null \
        || _t2_bad="$_t2_bad $_cap(服务面未注册 $_m)"
    if ! _cli_calls_cap "$_cap" && ! _dr1_composite "$_cap"; then
        if [ "$_m" != "get_stats" ] || \
           ! grep -rq '%s\.get_stats' "$CLI/src" 2>/dev/null; then
            _t2_bad="$_t2_bad $_cap(无用户面调用方)"
        fi
    fi
done
if [ -z "$_t2_bad" ]; then
    ok "T2 DR-1 关键能力三件套齐备（$_t2_n 项：网关登记 + 服务面注册 + 用户面调用）"
else
    bad "T2 DR-1 能力断链:$_t2_bad"
fi

_t3_bad=""
[ "$(grep -rl 'gw_syscall_error_response' "$ROOT/gateway/src" 2>/dev/null | wc -l)" -ge 2 ] \
    || _t3_bad="$_t3_bad 网关统一错误响应面缺失"
grep -rq 'cli_err_desc' "$CLI/src" 2>/dev/null || _t3_bad="$_t3_bad CLI 错误描述面缺失"
grep -rq 'g_cli_gw_err' "$CLI/src" 2>/dev/null || _t3_bad="$_t3_bad CLI 失败原因透传缺失"
grep -q 'airy_err_code_name' "$ERRN" 2>/dev/null || _t3_bad="$_t3_bad 错误码名称面缺失"
_sl_src="$CLI/src/cmd/cli_gw.c"
if [ -f "$_sl_src" ]; then
    _sl_bad="$(awk '
        /^[a-zA-Z_].*cli_gw_call\(/ { _f=1; _n=0; next }
        _f && /^}/ { _f=0; next }
        _f {
            _n++; _b[_n % 16]=$0;
            if ($0 ~ /return -1;/) {
                _hit=0;
                for (_i=1; _i<=15; _i++) {
                    if (_n-_i >= 1 && _b[(_n-_i) % 16] ~ /(g_cli_gw_err|cli_gw_err_set)/) { _hit=1; break }
                }
                if (!_hit) printf " 静默return-1@%d行", NR;
            }
        }
    ' "$_sl_src")"
    if [ -n "$_sl_bad" ]; then
        _t3_bad="$_t3_bad cli_gw_call$_sl_bad"
    fi
fi
if [ -z "$_t3_bad" ]; then
    ok "T3 DR-4 失败可判读（统一错误响应 + CLI 描述面 + 原因透传 + 名称面）"
else
    bad "T3 DR-4 失败可判读结构异常:$_t3_bad"
fi

_t4_n=0
_t4_bad=""
for _code in $(grep -rhoE 'AIRY_ERR_[A-Z0-9_]+' "$CLI/src" 2>/dev/null | sort -u); do
    _t4_n=$((_t4_n+1))
    # 契约头有两处权威：error_codes.h 及其按域拆出的 error_codes_*.h 数值码
    # （#define）与 err_class.h 的分类伪码（枚举成员，0.1.19 N1 ErrorModel v1
    # SSoT）；任一登记即合规。
    if ! grep -qE "^#define $_code\b" "$ERRS" "$ERRDIR"/error_codes_*.h 2>/dev/null && \
       ! grep -qE "^[[:space:]]*$_code[[:space:]]*=[[:space:]]*[0-9]+" "$ERRC" 2>/dev/null; then
        _t4_bad="$_t4_bad $_code(未登记契约)"; continue
    fi
    if ! grep -rqE "\{ *$_code," "$ERRDIR"/*.c 2>/dev/null && \
       ! grep -rqE "case $_code:" "$CLI/src" 2>/dev/null; then
        _t4_bad="$_t4_bad $_code(无可读名称)"
    fi
done
if [ "$_t4_n" -gt 0 ] && [ -z "$_t4_bad" ]; then
    ok "T4 DR-5 错误码契约完整（$_t4_n 项：契约登记 + 可读名称）"
else
    bad "T4 DR-5 错误码契约缺口:${_t4_bad:- 无错误码引用}"
fi

# EXC-T7(T5) 例外登记：门禁自检口径承认 CLI ⇄ TUI 同层内部边界为例外（见 T7 判据），
# 该边界内的 JSON Lines 事件流不计入 A-IPC 跨层调用面，T7 据此维护例外清单。
_t5_bad=""
grep -q 'verify_release_gates.sh' "$ROOT/tests/CMakeLists.txt" 2>/dev/null \
    || _t5_bad="$_t5_bad 门禁未注册到 ctest"
for _g in A S T; do
    grep -qE "^section \"$_g\" " "$0" 2>/dev/null || _t5_bad="$_t5_bad 分组 $_g 缺失"
done
if [ -z "$_t5_bad" ]; then
    ok "T5 DR-6 运行态门禁（ctest 注册 + A/S/T 分组齐备）"
else
    bad "T5 DR-6 运行态门禁异常:$_t5_bad"
fi

CMDL="$CLI/src/core/airy_cli_cmdline.c"
HELP_SRC="$CLI/src/cmd/cli_cmds.c"
FE_SRC="$CLI/src/core/airy_cli_frontend.c"
MAIN_SRC="$CLI/src/core/main.c"

_t6_bad=""
_t6_n=0
if [ -f "$CMDL" ]; then
    _t6_n="$(awk '/^const cli_command_t CLI_COMMANDS\[\] = \{/,/^\};/' "$CMDL" \
             | grep -cE '^[[:space:]]*\{ *"/')"
    _t6_impl="$(grep -rhoE '^int cmd_[a-z_0-9]+\(' "$CLI/src" 2>/dev/null \
                | sed 's/^int //;s/(//' | sort -u | wc -l)"
    if [ "$_t6_n" -eq 0 ]; then
        _t6_bad="$_t6_bad 命令面契约源 CLI_COMMANDS 为空"
    elif [ "$_t6_n" -ne "$_t6_impl" ]; then
        _t6_bad="$_t6_bad 表项($_t6_n)≠cmd_*实现($_t6_impl)：存在第二命令面或孤立实现"
    fi
    for _fn in $(awk '/^const cli_command_t CLI_COMMANDS\[\] = \{/,/^\};/' "$CMDL" \
                 | grep -oE 'cmd_[a-z_0-9]+' | sort -u); do
        grep -rqE "^int $_fn\(" "$CLI/src" 2>/dev/null \
            || _t6_bad="$_t6_bad 表项函数未定义:$_fn"
    done
    grep -qE '#define CLI_COMMANDS_COUNT \(sizeof\(CLI_COMMANDS\) / sizeof\(CLI_COMMANDS\[0\]\)\)' "$CMDL" \
        || _t6_bad="$_t6_bad 命令计数非 sizeof 派生（存在漂移风险）"
else
    _t6_bad="$_t6_bad 命令面契约源缺失:$CMDL"
fi
grep -q 'cli_commands_count' "$HELP_SRC" 2>/dev/null || _t6_bad="$_t6_bad /help 未遍历 SSoT"
# IS-14（P1-6）：C 侧 Tab 补全源已退役，补全唯一实现迁至 Rust TUI（app/input.rs tab_complete）。
if [ -n "$TUI_SRC" ] && grep -rq 'fn tab_complete' "$TUI_SRC/src" 2>/dev/null; then
    :
else
    _t6_bad="$_t6_bad Tab 补全实现缺失（Rust TUI tab_complete 未命中）"
fi
grep -q 'cli_run_tui_frontend' "$MAIN_SRC" 2>/dev/null || _t6_bad="$_t6_bad /tui 未收敛至唯一实现"
if [ -n "$SDK_CONSOLE" ]; then
    grep -qE '^\[\[bin\]\]' "$SDK_CONSOLE/Cargo.toml" 2>/dev/null \
        && _t6_bad="$_t6_bad 第二用户面复活（console 含 [[bin]]）"
    [ -f "$SDK_CONSOLE/src/main.rs" ] \
        && _t6_bad="$_t6_bad 第二用户面复活（console 含 src/main.rs）"
else
    skip "T6 判据6 console 仓未检出，第二用户面防复活降级"
fi
if [ -z "$_t6_bad" ]; then
    ok "T6 判据6 用户命令面唯一（CLI_COMMANDS $_t6_n 项 = cmd_* 实现；/help 遍历 SSoT；补全唯一实现在 Rust TUI；console 零可执行面）"
else
    bad "T6 判据6 命令面一致性异常:$_t6_bad"
fi

_t7_bad=""
grep -q 'EXC-T7(T2)' "$0" 2>/dev/null || _t7_bad="$_t7_bad T2 取证口径未登记例外"
grep -q 'EXC-T7(T5)' "$0" 2>/dev/null || _t7_bad="$_t7_bad T5 门禁自检未登记例外"
if [ -f "$FE_SRC" ]; then
    if grep -qE 'aipc|airy_ipc|AIPC' "$FE_SRC" 2>/dev/null; then
        _t7_bad="$_t7_bad 同层内部边界误用 A-IPC"
    fi
    grep -q 'execve' "$FE_SRC" 2>/dev/null \
        || _t7_bad="$_t7_bad 渲染层同层派生子进程形态缺失"
else
    _t7_bad="$_t7_bad 渲染层入口实现缺失:$FE_SRC"
fi
if [ -z "$_t7_bad" ]; then
    ok "T7 §0.1 通信铁律例外登记（CLI ⇄ TUI 同层内部边界，T2/T5 判据集双点登记 + 实现侧零 A-IPC 依赖）"
else
    bad "T7 通信铁律例外登记异常:$_t7_bad"
fi

_t8_bad=""
if [ -f "$INSTALL" ]; then
    grep -q 'ensure_cli_entry' "$INSTALL" 2>/dev/null \
        && _t8_bad="$_t8_bad install.sh 垫片生成器复活"
    grep -qE 'exec "\$_DIR/airy_cli"' "$INSTALL" 2>/dev/null \
        && _t8_bad="$_t8_bad install.sh 以垫片冒充 agentrt-tui"
    if ! grep -qE 'exec "\\\$AIRY_HOME/bin/airy_cli" --tui' "$INSTALL" 2>/dev/null; then
        _t8_bad="$_t8_bad install.sh 启动器未以 airy_cli 为唯一前端"
    fi
else
    _t8_bad="$_t8_bad install.sh 缺失"
fi
_t8_seen=0
for _f in "$LATEST_RT" "$SDK_AIRYMAXRT"; do
    [ -f "$_f" ] || continue
    _t8_seen=$((_t8_seen+1))
    if grep -qE '自动续接|将使用 airy_cli 作为前端|TUI_BIN|AIRYRT_FORCE_CLI|terminal_capable_tui' "$_f" 2>/dev/null; then
        _t8_bad="$_t8_bad 启动器接力逻辑残留:${_f##*/agent-workload/}"
    fi
done
[ "$_t8_seen" -eq 0 ] && _t8_bad="$_t8_bad 启动器副本全不可达"
if [ -z "$_t8_bad" ]; then
    ok "T8 垫片与接力禁止（install.sh 无垫片 + $_t8_seen 份启动器零接力残留）"
else
    bad "T8 垫片或接力残留:$_t8_bad"
fi

section "U" "B1 会话上下文轮次边界（上下文串轮防复发：历史门控 + 边界标记 + 轮次标注）"

_u_missing=""
_CTX="$TUI_SRC/src/app/context.rs"
_TASK="$TUI_SRC/src/app/task/mod.rs"
_MEM="$TUI_SRC/src/memory.rs"
_LOOP="$ROOT/daemons/agent_d/src/run/agent_run_loop.c"
_LOOP_POLICY="$ROOT/daemons/agent_d/src/run/agent_run_loop_policy.c"
_LOOP_SEED="$ROOT/daemons/agent_d/src/run/agent_run_loop_seed.c"
_LOOP_CAT="$ROOT/daemons/agent_d/src/run/agent_run_loop_catalog.c"
_LOOP_TC="$ROOT/daemons/agent_d/src/run/agent_run_loop_toolcall.c"
_ENG="$ROOT/daemons/agent_d/src/run/agent_run_engine.c"
_EXEC="$ROOT/daemons/agent_d/src/run/agent_run_exec.c"
_EXEC_PLAN="$ROOT/daemons/agent_d/src/run/agent_run_exec_plan.c"
_EXEC_TAIL="$ROOT/daemons/agent_d/src/run/agent_run_exec_tail.c"
for _f in "$_CTX" "$_TASK" "$_MEM" "$_LOOP" "$_LOOP_POLICY" "$_LOOP_SEED" "$_LOOP_CAT" "$_LOOP_TC" "$_ENG" "$_EXEC" "$_EXEC_PLAN" "$_EXEC_TAIL"; do
    [ -f "$_f" ] || _u_missing="$_u_missing $(basename "$_f")"
done
if [ -n "$_u_missing" ]; then
    bad "U0 B1 结构性文件缺失:$_u_missing"
else
    _u1_bad=""
    grep -q 'enum HistoryPolicy' "$_CTX" || _u1_bad="$_u1_bad 无 HistoryPolicy"
    grep -q 'Gated' "$_CTX" || _u1_bad="$_u1_bad 无 Gated 策略"
    grep -q 'fn needs_anaphora_history' "$_CTX" || _u1_bad="$_u1_bad 无指代检测"
    grep -qE 'chars\(\)\.count\(\) <= 8|len\(\) <= 8' "$_CTX" \
        && _u1_bad="$_u1_bad 纯长度判据回潮（短≠指代，误注入复活串轮）"
    if [ -z "$_u1_bad" ]; then
        ok "U1 Gated 历史门控存在且无纯长度判据（V1.1 机制）"
    else
        bad "U1 历史门控退化:$_u1_bad"
    fi

    if grep -q 'HIST_PREFIX' "$_CTX" && grep -q 'HIST_SUFFIX' "$_CTX" \
        && grep -q '【轮次边界】' "$_CTX"; then
        ok "U2 历史包裹标记与轮次边界声明存在（V1.3 机制）"
    else
        bad "U2 边界标记或轮次声明缺失:$_CTX"
    fi

    if grep -q '【轮次边界】' "$_LOOP_SEED" && grep -q 'cJSON_InsertItemInArray' "$_LOOP_SEED" \
        && grep -q '【轮次边界】' "$_EXEC_PLAN"; then
        ok "U3 agent_d 轮次约束兜底双侧存在（主对话头插 + GCCP plan 追加）"
    else
        bad "U3 agent_d 轮次约束兜底缺失"
    fi

    # 0.1.21 补丁：记忆写入面自 TUI 迁至 CLI（TUI 只读，写归运行侧），
    # turn 标注随之落在 cli_chat_mem_record_gw 的 metadata.tags；
    # TUI 召回面 parse_turn 仍解析同一标注，链路判定随结构迁移。
    _u4_cli_mem="$CLI/src/chat/cli_chat_memory.c"
    _u4_cli_sess="$CLI/src/chat/cli_chat_session.c"
    if grep -q 'turn:%lu' "$_u4_cli_mem" \
        && grep -q 'cli_chat_mem_turn_note' "$_u4_cli_mem" "$_u4_cli_sess" \
        && grep -q 'turn:' "$_MEM"; then
        ok "U4 记忆写入-召回轮次标注链路存在（CLI 写 mem.write 标注 turn:N，恢复回填计数）"
    else
        bad "U4 记忆轮次标注链路断裂（CLI 写入面缺 turn 标注或 TUI 召回不解析）"
    fi
fi

section "V" "B3 控制面/用户面隔离（[MODE:] 协议与内部标识符零泄漏：V3.1~V3.4 机制防回潮）"

_v_missing=""
_MODE="$TUI_SRC/src/app/mode/mod.rs"
_POLL="$TUI_SRC/src/app/poll/pending.rs"
_DISP="$TUI_SRC/src/app/dispatch.rs"
_TSK="$TUI_SRC/src/app/task/mod.rs"
# 0.1.21 后结构迁移：流式协议段诊断与思考链落定由 task.rs 移入 chat.rs
# （settle_stream_tail），V2/V2.1 的判据落点随之。task.rs 保留 /think 入口。
_CHAT="$TUI_SRC/src/app/chat.rs"
# 0.1.21 D-11：工具可见性改由 tool.list 真实目录驱动，白名单猜测退役。
_CAT="$TUI_SRC/src/app/toolcat.rs"
for _f in "$_MODE" "$_POLL" "$_DISP" "$_TSK" "$_CAT"; do
    [ -f "$_f" ] || _v_missing="$_v_missing $(basename "$_f")"
done
if [ -n "$_v_missing" ]; then
    bad "V0 B3 结构性文件缺失:$_v_missing"
else
    if grep -q 'pub struct StreamSanitizer' "$_MODE" \
        && grep -q 'stream_sanitizer\.feed' "$_POLL"; then
        ok "V1 流式中间态净化在位（V3.1：SSE 增量过 StreamSanitizer）"
    else
        bad "V1 流式净化缺失或未接线（poll.rs 直通上屏回潮）"
    fi

    if grep -q 'protocol_buf' "$_MODE" && grep -q '协议段已剥离' "$_TSK" "$_CHAT"; then
        ok "V2 协议段诊断通道在位（V3.2：剥出文本入 F3 而非删除）"
    else
        bad "V2 协议诊断通道断裂（剥出即丢弃，V3.2 退化）"
    fi

    if grep -q 'pub fn sanitize_reply' "$_MODE" \
        && grep -q 'fn strip_mode_segments' "$_MODE"; then
        ok "V3 非流式结构化解析在位（V3.3：前导元话语随标记剥离）"
    else
        bad "V3 结构化解析缺失（仅剥标记、保留元话语回潮）"
    fi

    # 负向扫描只覆盖生产编译面：`#[cfg(test)]` 门控的模块（tests/golden/e2e）
    # 用夹具构造入站 PendingApproval 数据，不越过渲染边界，不属于用户面透传。
    # sed 而非 grep -oP：BSD grep（macOS）无 -P，曾致 _v4_mods 恒空、
    # tests/golden 被误判为用户面裸透传（run #557 macOS release_gates 实证）。
    # 文件内联 `#[cfg(test)] mod tests { ... }` 同样非生产编译面：按 rustfmt
    # 顶格 `}` 收尾剥离后再扫，避免夹具里的字符串构造被误判（0.1.20 实证）。
    _v4_strip() {
        awk '
            skip { if ($0 ~ /^\}$/) skip = 0; next }
            /^[[:space:]]*#\[cfg\(test\)\][[:space:]]*$/ { pend = $0; isp = 1; next }
            isp && /^[[:space:]]*mod[[:space:]]+[A-Za-z0-9_]+[[:space:]]*\{[[:space:]]*$/ { isp = 0; skip = 1; next }
            isp { print pend; isp = 0 }
            { print }
        ' "$1"
    }
    _v4_mods=$(grep -rn -A1 '#\[cfg(test)\]' "$TUI_SRC/src" --include='*.rs' 2>/dev/null \
        | sed -n 's/.*mod \([a-z0-9_]*\);.*/\1/p' | sort -u)
    _v4_leak=""
    while IFS= read -r -d '' _rf; do
        # toolcat.rs 是工具名上屏的唯一装配点（label/event_line），其内部的
        # tool.to_string() 即「原样呈现 tool_id」的受控出口，不算裸透传。
        [ "$_rf" = "$_CAT" ] && continue
        _v4_skip=0
        for _m in $_v4_mods; do
            case "$_rf" in */"$_m".rs|*/"$_m"/*) _v4_skip=1; break ;; esac
        done
        if [ "$_v4_skip" -eq 0 ] && _v4_strip "$_rf" | grep -q 'tool\.to_string()'; then
            _v4_leak="$_v4_leak ${_rf#"$TUI_SRC"/}"
        fi
    done < <(find "$TUI_SRC/src" -name '*.rs' -print0)

    if grep -q 'pub fn label' "$_CAT" && grep -q 'tool\.list' "$_CAT" \
        && grep -q '未登记' "$_CAT" && grep -q 'toolcat::label' "$_DISP" \
        && ! grep -q '未知工具（已隐藏）' "$_DISP" "$_CAT" \
        && [ -z "$_v4_leak" ]; then
        ok "V4 工具可见性由 tool.list 目录驱动（D-11：未登记名加标记不隐藏，零白名单猜测）"
    else
        bad "V4 工具目录装配缺失或未知工具隐藏/裸透传回潮:${_v4_leak:- $_DISP}"
    fi
fi

_v2_engine="$ROOT/daemons/agent_d/src/run/agent_run_exec_tail.c"
_v2_task="$TUI_SRC/src/app/task/mod.rs"
_v2_block="$TUI_SRC/src/panels/chat/block.rs"
_v2_mem="$TUI_SRC/src/memory.rs"
_v2_mem_tests="$TUI_SRC/src/memory/tests.rs"
_v2_sess="$TUI_SRC/src/app/session.rs"
_v2_keys="$TUI_SRC/src/keys"
_v2_panel="$TUI_SRC/src/app/panel.rs"
section "V2" "B4 思维链原文泄漏（默认不上屏 / 不落长期记忆 / 恢复不回灌 V4.1~V4.3 防回潮）"

if grep -qF '思考链不再随 result 直出' "$_v2_engine" \
    && ! grep -qF 'cJSON_AddStringToObject(result, "reasoning"' "$_v2_engine" \
    && grep -qF '0.1.18 B4 起默认不上屏、不落长期记忆' "$_v2_task" "$_CHAT" \
    && grep -qF '0.1.18 B4：思考链不再生成 System 消息' "$_v2_block"; then
    ok "V2.1 V4.1 思考链默认不上屏（result 零直出 + 不生成 System 消息，含≤6行短链）"
else
    bad "V2.1 V4.1 思考链默认上屏回潮（result 直出或 System 消息渲染路径复活）"
fi

# 0.1.21 补丁：写入面迁至 CLI（TUI 只读后无任何写入口）。判据随结构改为
# 「CLI 写入签名只含 input+reply」+「TUI 无 push/save 写入口」+「恢复不取
# reasoning」，三者任一回潮即红（语义不变，锚点跟随真实结构）。
_v2_cli_mem="$CLI/src/chat/cli_chat_memory.c"
if ! grep -qE '(^|[[:space:]])fn (push|save)\(' "$_v2_mem" \
    && grep -qF 'static int cli_chat_mem_record_gw(const char *input, const char *reply)' "$_v2_cli_mem" \
    && grep -qF '只写用户输入与回复' "$_v2_cli_mem" \
    && grep -qF 'fn legacy_reasoning_never_reaches_recall()' "$_v2_mem_tests" \
    && grep -qF '恢复会话不得回灌思考链原文' "$_v2_sess" \
    && ! grep -q 'rec\.reasoning' "$_v2_sess"; then
    ok "V2.2 V4.2 思考链不落长期记忆且恢复不回灌（CLI 写入仅 input+reply + TUI 无写入口 + 恢复仅取 content）"
else
    bad "V2.2 V4.2 思考链落长期记忆或恢复回灌回潮（CLI 写入面 / memory.rs 写入口 / session.rs 恢复面）"
fi

if grep -qF '打开思考链独立视图（Alt+E）' "$_v2_panel" \
    && grep -rqF 'Alt+E：打开思考链独立视图' "$_v2_keys"; then
    ok "V2.3 V4.3 Alt+E 独立视图在位（能力未丢失：按需取用唯一数据源）"
else
    bad "V2.3 V4.3 思考链独立视图缺失（Alt+E 能力回退）"
fi

section "W" "B11 TUI 滚动/鼠标/焦点交互（滚动契约 SSoT 与判据 V11.1~V11.3 机制防回潮）"

_w_chat="$TUI_SRC/src/panels/chat/mod.rs"
_w_ctrl="$TUI_SRC/src/app/control/view.rs"
_w_entry="$TUI_SRC/src/entry/mainloop.rs"
_w_keys="$TUI_SRC/src/keys"
_w_pres="$TUI_SRC/src/present"
_w_tests="$TUI_SRC/src/app/tests"
_w_missing=""
for _f in "$_w_chat" "$_w_ctrl" "$_w_entry" "$_w_pres" "$_w_tests"; do
    [ -e "$_f" ] || _w_missing="$_w_missing $(basename "$_f")"
done
if [ -n "$_w_missing" ]; then
    bad "W0 B11 结构性文件缺失:$_w_missing"
else
    if grep -q 'app\.page_step = viewport' "$_w_chat" \
        && grep -q 'app\.chat_scroll_max = frame\.total' "$_w_chat"; then
        ok "W1 滚动契约渲染回写在位（V11.2：page_step=视口高度，resize 自动跟随）"
    else
        bad "W1 滚动契约回写断裂（渲染→控制面 SSoT 单向流退化）"
    fi

    if grep -q 'min(self\.chat_scroll_max)' "$_w_ctrl" \
        && grep -q 'saturating_sub(self\.page_step)' "$_w_ctrl" \
        && ! grep -q 'self\.scroll_offset = self\.scroll_offset\.saturating_add(10)' "$_w_ctrl"; then
        ok "W2 控制面钳位翻页在位（V11.3：无滚动量 no-op；固定常量翻页已废除）"
    else
        bad "W2 控制面滚动契约退化（钳位缺失或固定常量翻页回潮）"
    fi

    # 契约 5585e76 起为「默认捕获」：终端起点未捕获，循环头按 app.mouse_capture
    # 与实际终端态差分补发 Enable；退出与 panic 由 TerminalGuard 兜底 Disable，
    # Ctrl+M 仍可会话级关闭。判据只认这三件事，不绑定构造点所在文件。
    if grep -q 'let mut mouse_on = false' "$_w_entry" \
        && grep -q 'if app\.mouse_capture != mouse_on' "$_w_entry" \
        && grep -q 'EnableMouseCapture' "$_w_entry" \
        && grep -q 'mouse_capture: true' "$TUI_SRC"/src/app/*.rs \
        && grep -q 'DisableMouseCapture' "$TUI_SRC/src/engine/term/mod.rs"; then
        ok "W3 鼠标捕获唯一执行点在位（V11.1：默认捕获，Ctrl+M 差分切换，退出兜底关闭）"
    else
        bad "W3 鼠标捕获执行点散落或默认态回潮"
    fi

    if grep -q 'MouseEventKind::ScrollUp' "$_w_entry" \
        && grep -q 'wheel_lines(shift, ctrl)' "$_w_entry"; then
        ok "W4 滚轮事件分派在位（V11.1：修饰键语义 Shift 翻页/Ctrl 单行）"
    else
        bad "W4 滚轮事件分派缺失（捕获开启后滚轮无响应）"
    fi

    if grep -q 'pub fn render_focus' "$_w_chat" \
        && grep -rq 'ActivePanel::Focus => panels::chat::render_focus' "$_w_pres" \
        && grep -rq 'KeyCode::Char(.f.) | KeyCode::Char(.F.)' "$_w_keys"; then
        ok "W5 焦点视图路由与键位在位（Alt+F 全屏只读 + Esc 返回）"
    else
        bad "W5 焦点视图路由或键位断裂"
    fi

    if grep -rq 'fn b11_scroll_clamps_to_chat_scroll_max' "$_w_tests" \
        && grep -rq 'fn b11_wheel_lines_follows_modifiers' "$_w_tests" \
        && grep -rq 'fn b11_focus_open_snapshots_last_reply' "$_w_tests" \
        && grep -q 'fn b11_hint_covers_position_states' "$_w_chat"; then
        ok "W6 B11 单元测试防回潮在位（钳位/滚轮/焦点/位置指示契约）"
    else
        bad "W6 B11 单元测试缺失（契约回归无守卫）"
    fi
fi

_lg="$ROOT/atoms/coreloopthree/src/language_policy"
# §256：language-policy 策略载荷已迁出机制核至生态层 products/language-policy
# （数据契约经 airy_language_policy_ops.h 入核）；伞仓布局下源位于 agentrt 同级
# products 下，CI 取料落点为 agent-workload/products。全部缺失时 _lg 悬空
# → X0 结构性判红 fail-closed，符合门禁语义。
for _lg_cand in "$ROOT/atoms/coreloopthree/src/language_policy" \
                "$ROOT/../products/language-policy/src" \
                "$ROOT/agent-workload/products/language-policy/src"; do
    if [ -d "$_lg_cand" ]; then _lg="$_lg_cand"; break; fi
done
_lg_tests="$ROOT/atoms/coreloopthree/tests/unit/test_language_policy.c"
for _lg_cand in "$ROOT/atoms/coreloopthree/tests/unit/test_language_policy.c" \
                "$ROOT/../products/language-policy/tests/unit/test_language_policy.c" \
                "$ROOT/agent-workload/products/language-policy/tests/unit/test_language_policy.c"; do
    if [ -f "$_lg_cand" ]; then _lg_tests="$_lg_cand"; break; fi
done
section "X" "B6 语言策略校准与路由（校准异步化/容量 SSoT/阈值同源 V6.1~V6.3 机制防回潮）"

_lg_missing=""
for _f in "$_lg/canonical.h" "$_lg/lang_router.c" "$_lg/calibrator.c" \
          "$_lg/language_policy.c" \
          "$_lg_tests"; do
    [ -f "$_f" ] || _lg_missing="$_lg_missing $(basename "$_f")"
done
if [ -n "$_lg_missing" ]; then
    bad "X0 B6 结构性文件缺失:$_lg_missing"
else
    if grep -q 'void cal_worker_post' "$_lg/canonical.h" \
        && grep -q '懒启动' "$_lg/calibrator.c" \
        && grep -q 'cal_worker_stop(lp)' "$_lg/language_policy.c"; then
        ok "X1 校准后台 worker 异步化在位（V6.1：懒启动+pending 合并，首轮不阻塞请求路径）"
    else
        bad "X1 校准回潮为请求路径同步执行（V6.1 退化）"
    fi

    if grep -q '_Static_assert' "$_lg/canonical.h" \
        && grep -q 'AIRY_LANG_PROFILE_MAX \* sizeof' "$_lg/canonical.h" \
        && grep -q '>= AIRY_LANG_PROFILE_MAX' "$_lg"/*.c; then
        ok "X2 画像容量 SSoT 统一在位（V6.2：_Static_assert 绑定 + 越界 fail-fast 拒收）"
    else
        bad "X2 画像容量绑定断裂（容量宏与结构体数组失去一致性约束）"
    fi

    if grep -q 'profile->ratio_high > 0.0 ? profile->ratio_high' "$_lg/lang_router.c" \
        && grep -q 'AIRY_LANG_RATIO_HIGH_DEFAULT' "$_lg/canonical.h" \
        && ! grep -Eq 'ratio (>|\?) 1\.2|1\.2 .*→ en' "$_lg/lang_router.c"; then
        ok "X3 路由阈值画像化在位（V6.3：改画像即改阈值，SSoT 宏回退）"
    else
        bad "X3 路由阈值硬编码回潮（V6.3 同源同值断裂）"
    fi

    if grep -q '"version", 2' "$_lg"/*.c \
        && grep -q 'test_route_threshold_from_profile' "$_lg_tests"; then
        ok "X4 阈值持久化与测试守卫在位（version 2 契约 + V6.3 单元测试）"
    else
        bad "X4 阈值持久化契约或测试守卫缺失"
    fi
fi

_tui="$TUI_SRC/src/app"
_ad="$ROOT/daemons/agent_d"
section "Y" "B2 首字延迟与零反馈（流式契约/零反馈/打字机解耦/分段耗时 V2.1~V2.4 机制防回潮）"

if grep -Eq '(daemon_rpc_call_stream|rpc_stream_idle)\([^,]+, *"complete_stream"' "$_ad/src/run/agent_run_loop.c" \
    && grep -q 'RUN_DELTA_STACK' "$_ad/src/run/agent_run_loop_policy.c" \
    && grep -q 'AIRY_MALLOC(dlen + 1)' "$_ad/src/run/agent_run_loop_policy.c" \
    && ! grep -Eq 'daemon_rpc_call\([^,]+, *"complete"' "$_ad/src/run/agent_run_loop.c" \
        "$_ad/src/run/agent_run_loop_policy.c" "$_ad/src/run/agent_run_loop_exec.c" \
        "$_ad/src/run/agent_run_loop_seed.c" "$_ad/src/run/agent_run_loop_catalog.c" \
        "$_ad/src/run/agent_run_loop_toolcall.c"; then
    ok "Y1 流式契约在位（V2.1/V2.2：complete_stream 真实增量，超限堆扩容不截断不丢内容）"
else
    bad "Y1 流式契约回潮（退化为非流式 complete 或定长截断）"
fi

if grep -Fq 'fn begin_busy(' "$_tui/control/lifecycle.rs" \
    && grep -q '已受理' "$_tui/control/lifecycle.rs"; then
    ok "Y2 零反馈消除在位（V2.3：begin_busy 唯一入口，首 busy 帧即「已受理 · N.Ns」）"
else
    bad "Y2 零反馈回潮（请求发出到首字节之间无可见状态）"
fi

if grep -q '本地打字机已移除' "$_tui/poll/pending.rs" \
    && ! grep -q 'typewriter' "$_tui/poll/pending.rs" \
    && ! grep -q 'typewriter' "$_tui/mod.rs" \
    && ! grep -q 'streaming_reveal' "$_tui/poll/pending.rs" \
    && grep -q '结果到达即落定' "$_tui/poll/pending.rs"; then
    ok "Y3 打字机已移除且落定无 reveal 门控（§5A.3 W4 裁定：合帧/真流式取代打字机）"
else
    bad "Y3 本地打字机 reveal 回潮（上屏动画门控落定或为落定引入附加延迟）"
fi

if grep -q 'AIRY_RS_K_THINK_MS' "$_ad/src/run/agent_run_exec_tail.c" \
    && grep -q 'AIRY_RS_K_LLM_MS' "$_ad/src/run/agent_run_exec_tail.c" \
    && grep -q 'AIRY_RS_K_TOOL_MS' "$_ad/src/run/agent_run_exec_tail.c"; then
    ok "Y4 分段耗时落盘在位（think/llm/tool 三段度量，V2.1 不达标可分段归因）"
else
    bad "Y4 分段耗时缺失（首字延迟不可归因）"
fi

if grep -q '900B payload not truncated' "$_ad/tests/test_run_loop.c" \
    && grep -rq 'fn stream_delta_lands_on_arrival_and_settles' "$_tui/tests" \
    && grep -rq 'fn begin_busy_marks_request_start' "$_tui/tests"; then
    ok "Y5 B2 测试守卫在位（V2.2 截断回归 + V2.3 零反馈 + V2.4 移除语义 Rust 断言）"
else
    bad "Y5 B2 测试守卫缺失"
fi

_zrr="$ROOT/daemons/sched_d/src/roadmap/roadmap_rpc.c"
section "Z" "B8 架构文档名实一致（V8.3 roadmap_status 实例状态名防回潮）"

# 0.1.21 L-11：注册形态由逐条 register 收敛为 method_desc_t 表 + register_all，
# 门禁断言「名字在注册表且经表驱动注册」而非固定调用式，避免把重构误判为回潮。
if grep -q '"roadmap_status"' "$_zrr" \
    && grep -q 'disp_register_all' "$_zrr" \
    && [ -n "$(dispatch_cap_row "sched.roadmap_status")" ] \
    && grep -q '`roadmap_status`' "$ROOT/daemons/sched_d/README.md" \
    && grep -q 'roadmap_status' "$ROOT/daemons/gateway_d/README.md" \
    && ! grep -rq --exclude-dir=.git --include='*.c' --include='*.h' --include='*.rs' --include='*.md' 'roadmap_stats' "$ROOT"; then
    ok "Z1 roadmap_status 名实一致在位（V8.3：仅就绪态与服务标识，全树旧名零残留）"
else
    bad "Z1 roadmap_stats 名实不符回潮（handler/注册表/README 不同步或旧名残留）"
fi

_wc="$ROOT/daemons/mem_d/src/engine/compress.c"
_wh="$ROOT/daemons/mem_d/src/engine/compress.h"
_wch="$ROOT/daemons/mem_d/src/handlers/cache_handlers.c"
_wsr="$ROOT/daemons/llm_d/src/rpc/service_request.c"
_wsc="$ROOT/daemons/llm_d/src/rpc/service_cache.c"
_wlh="$ROOT/daemons/mem_d/src/handlers/ledger_handlers.c"
section "AA" "B5 压缩/缓存安全门禁（V5.1~V5.3 fail-closed 防回潮）"

if grep -q '\.l2_enabled = 0, /\* 默认关' "$_wc" \
    && grep -q '\.gate = { \.grayscale_enabled = 0, \.acr = -1\.0, \.ttft_ms = -1\.0 }' "$_wc" \
    && grep -q 'COMPRESS_GATE_MIN_ACR' "$_wh" \
    && grep -q 'COMPRESS_GATE_MAX_TTFT_MS' "$_wh"; then
    ok "AA1 V5.1 L2 默认关 + 门禁默认全关 fail-closed（未过门禁不得生效）"
else
    bad "AA1 V5.1 L2/门禁默认值回潮为开（compress.c/compress.h）"
fi

if grep -q 'mem_cache_admit' "$_wch" \
    && grep -q '!cacheable' "$_wsc" \
    && grep -q 'manager->cacheable' "$_wsr"; then
    ok "AA2 V5.2 缓存双门在位（调用方 cacheable 声明 + mem_d 敏感面 admit 拒绝）"
else
    bad "AA2 V5.2 缓存敏感面双门缺失（cache_handlers/service_cache/service_request）"
fi

if grep -q 'gate->acr < COMPRESS_GATE_MIN_ACR' "$_wc" \
    && grep -q 'gate->ttft_ms > COMPRESS_GATE_MAX_TTFT_MS' "$_wc" \
    && grep -q '"acr"' "$_wlh" \
    && grep -q '"ttft_ms"' "$_wlh"; then
    ok "AA3 V5.3 gate 数值语义在位（阈值判定 + acr/ttft JSON 数值暴露，非桩值）"
else
    bad "AA3 V5.3 gate 阈值判定或数值暴露链缺失（compress.c/ledger_handlers.c）"
fi

section "AB" "B7 工作大厅退役防回潮（S30-P0-4 裁决：状态权威收敛至 sched_d DAG）"

# 大厅状态机（work_hall）、事件存储（hall_store）与治理（governance）在
# 0.1.21 整体退役，V7.x 的超时/恢复语义不再有承载件。原 AB1~AB5 对已删
# 文件取字面证据，恒红且无法证伪运行面。判据改为守卫退役边界本身：
# 目录不复活、符号不外泄、两处生产必需件仍在归位路径、权威 DAG 引擎在位。
_ab_bad=""
[ -d "$ROOT/atoms/coreloopthree/src/work_hall" ] && _ab_bad="$_ab_bad 大厅目录复活"
_ab_hits="$(grep -rn 'airy_work_hall_\|airy_hall_store_\|airy_governance_' \
    "$ROOT/atoms" "$ROOT/daemons" "$ROOT/tools" \
    --include='*.c' --include='*.h' 2>/dev/null | grep -v '/tests/' || true)"
[ -n "$_ab_hits" ] && _ab_bad="$_ab_bad 大厅符号外泄"
[ -f "$ROOT/atoms/coreloopthree/src/dispatch/artifact_validator.c" ] \
    || _ab_bad="$_ab_bad 产物验证器未归位"
[ -f "$ROOT/atoms/coreloopthree/src/registry/agent_registry.c" ] \
    || _ab_bad="$_ab_bad 执行单元注册表未归位"
[ -f "$ROOT/daemons/sched_d/src/dag/sched_dag_engine.c" ] \
    || _ab_bad="$_ab_bad sched_d DAG 权威缺失"
if [ -z "$_ab_bad" ]; then
    ok "AB1 大厅域已退役且状态权威唯一（sched_d DAG；验证器/注册表归位在位，符号零外泄）"
else
    bad "AB1 大厅域退役回潮:$_ab_bad"
fi

section "AC" "B10 update 事务化与互斥（版本目录+current 原子切换 / mkdir 互斥 / intent 幂等重放 V10.1~V10.4 防回潮）"

case "$(sdk_ready; echo $?)" in
    0)
        _b10="$SDK_AIRYMAXRT"
        if grep -qF 'TMPD="$AIRY_HOME/releases/.staging.$$"' "$_b10" \
            && grep -qF 'ln -sfn "$target" "$AIRY_HOME/current"' "$_b10" \
            && grep -qF 'mv "$extracted" "$rel"' "$_b10" \
            && grep -q '永不就地改写已发布版本目录' "$_b10"; then
            ok "AC1 V10.1 事务化消除空窗（staging 临时目录 + rename 就位 + current 符号链接原子切换）"
        else
            bad "AC1 V10.1 update 回潮为就地覆盖（staging/rename/current 切换链缺失）"
        fi

        if grep -qF 'mkdir "$lk" 2>/dev/null' "$_b10" \
            && grep -q '另一更新进程持锁运行中' "$_b10" \
            && grep -qF 'upd_lock_rel() {' "$_b10" \
            && grep -qF 'upd_lock_acq || return 1' "$_b10"; then
            ok "AC2 V10.2 互斥锁在位（mkdir 独占 + 并发显式拒绝提示 + 全路径释放）"
        else
            bad "AC2 V10.2 update 互斥缺失（并发 update 互踩风险）"
        fi

        if grep -q 'sha256 校验失败，拒绝安装' "$_b10" \
            && grep -q '缺少 sha256 期望值，拒绝安装（防供应链绕过）' "$_b10" \
            && grep -q '制品自检失败（bin/ 关键组件缺失）' "$_b10" \
            && grep -q '制品自检失败（lib/${_py} python 运行时缺失）' "$_b10"; then
            ok "AC3 V10.3 校验/自检失败显式报错且保留上一可用版本（含失败原因）"
        else
            bad "AC3 V10.3 校验/自检失败静默回滚或吞错（用户不可见原因）"
        fi

        if grep -qF 'upd_intent_set() {' "$_b10" \
            && grep -qF 'upd_intent_clear() {' "$_b10" \
            && grep -qF 'upd_boot_recover() {' "$_b10" \
            && grep -q '在途更新恢复未完成（保留 intent 待下次重试）' "$_b10"; then
            ok "AC4 V10.4 intent 幂等重放+启动自恢复（中断更新可续、不二义）"
        else
            bad "AC4 V10.4 更新 intent 幂等重放/启动自恢复缺失（中断更新不可续）"
        fi

        if grep -qF 'rm -rf "${AIRY_HOME}/releases/$from_id"' "$_b10" \
            && grep -q '无可用回滚目标（releases/ 仅含当前版本）' "$_b10" \
            && grep -q '管理命令（update 等）不 source 旧制品 env/secrets 脚本' "$_b10"; then
            ok "AC5 V10.4 回滚终态移除被放弃版本（二次回滚显式拒绝）+ 管理命令免注入损坏脚本"
        else
            bad "AC5 V10.4 回滚乒乓回切或损坏脚本阻断更新自救通道"
        fi
        ;;
    1)
        skip "AC B10 事务化断言（sdk airymaxrt 未检出，跳过）"
        ;;
    *)
        bad "AC B10 AIRY_GATE_SDK_AIRYMAXRT 显式指定但文件缺失: $SDK_AIRYMAXRT"
        ;;
esac

section "AD" "B9 macOS 平台探测收敛与干净机发布门禁（V9.1~V9.4 防回潮）"

case "$(sdk_ready; echo $?)" in
    0)
        _b9="$SDK_AIRYMAXRT"
        if grep -qF '拒绝静默降级为 minimal' "$_b9" \
            && grep -qF '硬件探测失败，无法自动评估画像；请显式设置 AIRYRT_PROFILE=full|minimal 后重试' "$_b9"; then
            ok "AD1 V9.1/V9.2 探测失败显式失败（不伪装成 minimal 降级 → 不裁剪 daemon）"
        else
            bad "AD1 V9.1 探测失败静默降级回潮（macOS 恒判 minimal 裁剪 daemon）"
        fi

        if grep -qF 'if command -v ldd >/dev/null 2>&1; then' "$_b9" \
            && grep -qF '运行库: 平台无 ldd，跳过动态库解析检查' "$_b9"; then
            ok "AD2 V9.3 ldd 调用有守卫（非 Linux 平台不误报运行库缺失）"
        else
            bad "AD2 V9.3 无守卫调用 ldd 误报（macOS doctor 假缺失）"
        fi
        ;;
    1)
        skip "AD B9 平台探测断言（sdk airymaxrt 未检出，跳过）"
        ;;
    *)
        bad "AD B9 AIRY_GATE_SDK_AIRYMAXRT 显式指定但文件缺失: $SDK_AIRYMAXRT"
        ;;
esac

_mch="$ROOT/.github/workflows/macos-clean-host.yml"
_mchk="$ROOT/.github/scripts/release/verify-macos-clean-host.sh"
if [ -f "$_mch" ] && [ -f "$_mchk" ] \
    && grep -Eq 'macos-(latest|15)' "$_mch" \
    && grep -qF 'macos-15-intel' "$_mch" \
    && grep -qF 'gateway online' "$_mchk" \
    && grep -qF '要求 N==M 且 M>0' "$_mchk"; then
    ok "AD3 V9.4 macOS 干净机发布门禁在位（arm-64/x86-64 双腿 + gateway online N==M 出证）"
else
    bad "AD3 V9.4 macOS 干净机发布门禁缺失（V9.4 三平台 smoke 未纳入）"
fi

section "AE" "B12 §12.12（乙）安装/更新唯一事实源（V12.1 三式各一条 + V12.2 第二事实源零命中 + npm 薄壳契约）"

# V12.1：README 双语三式各仅一条——curl/irm/npm 安装入口每式恰一行，
# 多入口或文案漂移都会稀释"唯一事实源 + 薄壳通道集"语义。
_ae1_bad=""
for _rd in "$ROOT/README.md" "$ROOT/README_zh.md"; do
    [ -f "$_rd" ] || { _ae1_bad="$_ae1_bad $(basename "$_rd")(缺失)"; continue; }
    [ "$(grep -c 'releases/download/latest/install\.sh | bash' "$_rd")" = "1" ] \
        || _ae1_bad="$_ae1_bad $(basename "$_rd"):curl"
    [ "$(grep -c 'releases/download/latest/install\.ps1 | iex' "$_rd")" = "1" ] \
        || _ae1_bad="$_ae1_bad $(basename "$_rd"):irm"
    [ "$(grep -c 'npm install -g @openairymax/agentrt' "$_rd")" = "1" ] \
        || _ae1_bad="$_ae1_bad $(basename "$_rd"):npm"
done
if [ -z "$_ae1_bad" ]; then
    ok "AE1 V12.1 三式各仅一条（README 双语 curl/irm/npm 单行入口）"
else
    bad "AE1 三式入口漂移:$_ae1_bad"
fi

# V12.2（B2 裁决：维持移除 + 修正门禁谓词）：api.atomgit.com 行仅当同行
# 出现 contents 读取或 base64 解码时判为第二事实源；release 管理面 CRUD
# 端点（创建 Release/上传/删除附件）是发布链合法职责，不误判。客户端
# 消费面（install.sh/install.ps1/latest 启动器/npm 薄壳）零 API 直读零豁免。
_rel_plane=("$ROOT/.github/workflows/release.yml")
for _f in "$ROOT"/.github/workflows/release-*.yml; do
    [ -f "$_f" ] && _rel_plane+=("$_f")
done
_ae2_client="$(grep -rn 'api\.atomgit\.com' \
    "$ROOT/scripts/install.sh" "$ROOT/scripts/install.ps1" \
    "$ROOT/latest/airymaxrt" "$ROOT/packaging/npm" 2>/dev/null || true)"
_ae2_rel="$(grep -n 'api\.atomgit\.com' "${_rel_plane[@]}" 2>/dev/null \
    | grep -E 'contents|base64' || true)"
if [ -z "$_ae2_client" ] && [ -z "$_ae2_rel" ]; then
    ok "AE2 V12.2 第二事实源零命中（客户端面零 API 直读；release 平面零 contents/base64 消费）"
else
    [ -n "$_ae2_client" ] && bad "AE2 客户端消费面 API 直读残留: $(echo "$_ae2_client" | tr '\n' ' ')"
    [ -n "$_ae2_rel" ] && bad "AE2 release 平面 contents/base64 消费残留: $(echo "$_ae2_rel" | tr '\n' ' ')"
fi

# N-1~N-5：npm 薄壳契约——包名固定、唯一网络目标为 release 附件面、
# 零安装逻辑复制（解包/校验实现只存在于安装器本体，薄壳仅转交）。
_ae3_bad=""
grep -q '"name": "@openairymax/agentrt"' "$ROOT/packaging/npm/package.json" \
    || _ae3_bad="$_ae3_bad 包名漂移"
_jsh="$ROOT/packaging/npm/bin/airymaxrt.js"
grep -qF "const RELEASE_BASE = 'https://atomgit.com/openairymax/agentrt/releases/download'" "$_jsh" \
    || _ae3_bad="$_ae3_bad RELEASE_BASE 附件面漂移"
_hosts="$(grep -ohE 'https?://[^"'\'' ]+' "$_jsh" 2>/dev/null \
    | grep -v '^https://atomgit.com/openairymax/agentrt/releases/download' | sort -u || true)"
[ -z "$_hosts" ] || _ae3_bad="$_ae3_bad 越界网络目标: $(echo "$_hosts" | tr '\n' ' ')"
grep -qE 'install\.sh|install\.ps1' "$_jsh" || _ae3_bad="$_ae3_bad 未转交安装器（薄壳语义破裂）"
if command -v node >/dev/null 2>&1; then
    node --check "$_jsh" 2>/dev/null || _ae3_bad="$_ae3_bad node --check 语法失败"
fi
if [ -z "$_ae3_bad" ]; then
    ok "AE3 N-1~N-5 npm 薄壳契约（包名/唯一附件面/零越界主机/转交语义/语法）"
else
    bad "AE3 npm 薄壳契约破裂:$_ae3_bad"
fi

# S1/S5 接线入库（hub tools 仓未检出时发布侧降级，与 K 组同口径）：
# 阶段 4.6 latest 附件强刷 fail-closed + prune latest 保护 + publish-npm
# needs publish-atomgit（附件刷新与 npm publish 同 run 强绑定）。
_ae4_bad=""
if [ -f "$PUBLISH" ]; then
    # 强刷判据按语义断言而非字面量：0.1.21 的续传补充把 `AIRY_FORCE_UPLOAD=1`
    # 改成可被调用方置 0 的默认表达式（慢链路重跑不再全量重传已落地附件），
    # 缺省值仍是 1 = 先删后传，强刷仍是缺省行为。按旧字面量断言会在 tools pin
    # 前推后误判断裂（run 48964828574 实证：AE4 报「阶段4.6 强刷缺失」而同一
    # 文件的默认值就是 1）。这里钉住「默认 1 且驱动 upload_asset」这一形态：
    # 若上游改成默认 0 或换别的变量驱动，判据照样判红。
    grep -qF 'AIRY_FORCE_UPLOAD="${AIRY_FORCE_UPLOAD:-1}" upload_asset' "$PUBLISH" \
        || _ae4_bad="$_ae4_bad 阶段4.6 latest 强刷缺失"
    grep -q 'LATEST_FAIL' "$PUBLISH" \
        || _ae4_bad="$_ae4_bad latest 面 fail-closed 缺失"
    _prune=""
    for _c in "$ROOT/_tools/scripts/ci/release/airy_release_prune.py" \
              "$ROOT/../../tools/scripts/ci/release/airy_release_prune.py"; do
        [ -f "$_c" ] && { _prune="$_c"; break; }
    done
    if [ -f "$_prune" ]; then
        grep -qF 'PROTECTED = {"latest"}' "$_prune" \
            || _ae4_bad="$_ae4_bad prune latest 保护缺失"
    else
        _ae4_bad="$_ae4_bad prune 脚本缺失"
    fi
else
    skip "AE4 发布侧断言（hub tools 仓未检出，判据无法执行）"
fi
_ry="$ROOT/.github/workflows/release-publish.yml"
[ -f "$_ry" ] || _ry="$ROOT/.github/workflows/release.yml"
grep -q '^  publish-npm:' "$_ry" || _ae4_bad="$_ae4_bad publish-npm job 缺失"
grep -qF 'needs: [publish-atomgit]' "$_ry" || _ae4_bad="$_ae4_bad publish-npm 未强绑附件刷新 job"
if [ -z "$_ae4_bad" ]; then
    ok "AE4 发布链接线在位（4.6 强刷 fail-closed + prune latest 保护 + npm 同 run 强绑定）"
else
    bad "AE4 发布链接线断裂:$_ae4_bad"
fi

section "AF" "B13 §12.13 运行期 supervisor（V13.4 双面单路径 + V13.5 空允许集 + V13.2 接线 + gateway 无端点防回归 + 命名更正留证）"

# AF1（V13.4）：daemon 群唯一拉起路径 = supervisor_d 声明驱动调谐。启动器双面
# （sdk 开发面 SSoT + latest 发布面）各自 `nohup "` 恰 1 处且目标为 supervisor_d，
# 双面内容一致防分叉（复刻 latest: refresh the launcher 先例的机器化）。
_af1_bad=""
_rt_lu="$ROOT/latest/airymaxrt"
for _lu in "$_rt_lu"; do
    [ -f "$_lu" ] || { _af1_bad="$_af1_bad $(basename "$(dirname "$_lu")")(缺失)"; continue; }
    [ "$(grep -c 'nohup "' "$_lu")" = "1" ] || _af1_bad="$_af1_bad $_lu:nohup非唯一"
    grep -q 'nohup "$SUPERVISOR_BIN"' "$_lu" || _af1_bad="$_af1_bad $_lu:唯一nohup非supervisor"
done
if [ -f "$_rt_lu" ] && [ -f "$SDK_AIRYMAXRT" ]; then
    cmp -s "$_rt_lu" "$SDK_AIRYMAXRT" || _af1_bad="$_af1_bad latest与sdk启动器分叉"
fi
if [ -z "$_af1_bad" ]; then
    ok "AF1 V13.4 启动双面单路径（nohup 恰 1 且为 supervisor_d；latest≡sdk SSoT 归一）"
else
    bad "AF1 启动单路径破裂:$_af1_bad"
fi

# AF1m（0.1.21 对话不可用回归）：随包启动器必须摄取 managed.d 托管片段，
# 且 supervisor 复用分支不得把 AIRYRT_LAUNCH_CORE 清空/截断。此前 sdk 启动器
# 缺 ingest 函数面，llama-server 从未进入声明表；复用时又把 CORE 写成空，
# 下次整栈重启核心声明一并丢失。此处从 latest 启动器抽取真实函数执行验证。
_af1m_dir="$TMP/af1m"
mkdir -p "$_af1m_dir"
if [ -f "$_rt_lu" ]; then
    for _fn in decl_get decl_del sup_ep_valid sup_core_drop sup_ingest_managed \
               launch_decl_sync upsert_profile_var sed_inplace; do
        sed -n "/^${_fn}() {/,/^}$/p" "$_rt_lu" > "$_af1m_dir/$_fn.sh"
    done
    if bash -c '
        set -euo pipefail
        D="$1"
        for fn in decl_get decl_del sup_ep_valid sup_core_drop sup_ingest_managed \
                  launch_decl_sync upsert_profile_var sed_inplace; do
            . "$D/$fn.sh"
        done
        log() { :; }
        h="$D/home"
        mkdir -p "$h/config/managed.d" "$h/local/bin"
        cp /bin/sh "$h/local/bin/llama-server"
        AIRY_HOME="$h"
        PROFILE_ENV="$h/config/profile.env"
        SUPERV_AUX_ALL="monit_d notify_d"
        LLM_BIN=""
        MODEL_CONFIG="$h/config/model.yaml"
        printf "AIRY_PROFILE=full\nAIRYRT_LAUNCH_CORE=llm_d gateway_d\n" > "$PROFILE_ENV"
        cat > "$h/config/managed.d/llamacpp.env" <<EOF
AIRYRT_MANAGED_NAME=llama_server
AIRYRT_MANAGED_BIN=$h/local/bin/llama-server
AIRYRT_MANAGED_EP=tcp:11435
AIRYRT_MANAGED_ARGS=-m /models/qwen.gguf --port 11435
AIRYRT_MANAGED_MEM=9G
AIRYRT_MANAGED_READY=120
EOF
        SUPERV_REUSE=1 CORE_DECL_ALL="llm_d think_d agent_d tool_d gateway_d"
        launch_decl_sync ""
        core="$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_CORE)"
        case " $core " in *" llm_d "*) ;; *) echo "复用分支丢核心声明: [$core]"; exit 1;; esac
        case " $core " in *" llama_server "*) ;; *) echo "托管片段未并入 CORE: [$core]"; exit 1;; esac
        [ "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_BIN_llama_server)" = "$h/local/bin/llama-server" ]
        [ "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_EP_llama_server)" = "tcp:11435" ]
        [ "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_MEM_llama_server)" = "9G" ]
        [ "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_READY_llama_server)" = "120" ]
        [ "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_MANAGED)" = "llama_server" ]
        rm -f "$h/config/managed.d/llamacpp.env"
        launch_decl_sync ""
        core="$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_CORE)"
        case " $core " in *" llama_server "*) echo "撤销片段后托管声明未清退: [$core]"; exit 1;; esac
        [ -z "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_BIN_llama_server)" ]
        [ -z "$(decl_get "$PROFILE_ENV" AIRYRT_LAUNCH_MANAGED)" ]
    ' _ "$_af1m_dir" 2>"$_af1m_dir/err"; then
        ok "AF1m 启动器摄取 managed.d 且复用不清空 CORE（撤销后清退）"
    else
        bad "AF1m 启动器声明同步回归: $(tail -1 "$_af1m_dir/err" 2>/dev/null)"
    fi
else
    bad "AF1m latest/airymaxrt 缺失，无法验证声明同步"
fi

# AF1n（0.1.21 运行逻辑审计 D5）：supervisor 只在启动时装载一次声明，
# 启动器必须在复用活 supervisor 前比较运行态势指纹（声明行 + managed.d
# 片段 + model.yaml + 核心/托管二进制），变化即重启重新装载，否则切换
# 模型/升级二进制永不生效。此处从 latest 启动器抽取真实函数验证稳定性
# 与 managed/模型漂移检出；并核对启动流程存在漂移重启与快照写入。
_af1n_bad=""
if [ -f "$_rt_lu" ]; then
    for _fn in sha256_file ver_resolve decl_get launch_state_sig; do
        sed -n "/^${_fn}() {/,/^}$/p" "$_rt_lu" > "$_af1m_dir/$_fn.sh"
    done
    if bash -c '
        set -euo pipefail
        D="$1"
        for fn in sha256_file ver_resolve decl_get launch_state_sig; do
            . "$D/$fn.sh"
        done
        h="$D/sig"
        mkdir -p "$h/config/managed.d" "$h/run"
        AIRY_HOME="$h"; PROFILE_ENV="$h/config/profile.env"
        RUNTIME_DIR="$h/run"; MODEL_CONFIG="$h/config/model.yaml"
        SUPERVISOR_BIN=/bin/sh; LLM_BIN=/bin/sh
        THINK_BIN=""; AGENT_BIN=""; TOOL_BIN=""; GATEWAY_BIN=""
        SCRIPT_DIR="$D"
        printf "AIRYRT_LAUNCH_CORE=llm_d gateway_d\nAIRYRT_LAUNCH_ARGS_gateway_d=-h 127.0.0.1 -p 2027\n" > "$PROFILE_ENV"
        printf "v1\n" > "$MODEL_CONFIG"
        printf "AIRYRT_MANAGED_NAME=llama_server\nAIRYRT_MANAGED_BIN=/bin/sh\nAIRYRT_MANAGED_EP=tcp:11435\n" \
            > "$h/config/managed.d/llamacpp.env"
        s1="$(launch_state_sig)"
        [ "$s1" = "$(launch_state_sig)" ] || { echo "指纹不稳定"; exit 1; }
        printf "AIRYRT_MANAGED_NAME=llama_server\nAIRYRT_MANAGED_BIN=/bin/sh\nAIRYRT_MANAGED_EP=tcp:11436\n" \
            > "$h/config/managed.d/llamacpp.env"
        s2="$(launch_state_sig)"
        [ "$s2" != "$s1" ] || { echo "managed 片段漂移未检出"; exit 1; }
        printf "v2\n" > "$MODEL_CONFIG"
        s3="$(launch_state_sig)"
        [ "$s3" != "$s2" ] || { echo "model.yaml 漂移未检出"; exit 1; }
    ' _ "$_af1m_dir" 2>"$_af1m_dir/sig.err"; then
        ok "AF1n 运行态势指纹稳定且检出 managed/model 漂移"
    else
        _af1n_bad="$_af1n_bad 指纹行为:$(tail -1 "$_af1m_dir/sig.err" 2>/dev/null)"
    fi
    grep -q 'launch_state_sig >"$RUNTIME_DIR/launch.snapshot"' "$_rt_lu" ||
        _af1n_bad="$_af1n_bad 缺少快照写入"
    grep -q 'SUPERV_REUSE=0' "$_rt_lu" ||
        _af1n_bad="$_af1n_bad 缺少漂移后置不复用"
else
    _af1n_bad="$_af1n_bad latest/airymaxrt 缺失"
fi
if [ -z "$_af1n_bad" ]; then
    ok "AF1n 启动器漂移检测并重启 supervisor 重新装载期望态"
else
    bad "AF1n 运行态势漂移链路缺失:$_af1n_bad"
fi

# AF1o（0.1.21 运行逻辑审计 D2/D3/D4/D6/D8/D12）：逐项核对运行期修复锚点——
# supervisor 日志根与 AIRY_LOG_DIR 契约对齐；安装态 airy-local 转发脚本自锚定
# 并导出 AIRY_HOME；停止/升级兜底清理 managed 托管进程；managed 在线判定走
# 端点探活、启动等待端点就绪；airy-local 切换模型同步 model.yaml。
_af1o_bad=""
_af1o_decl="$ROOT/daemons/supervisor_d/src/decl/decl.c"
if [ -f "$_af1o_decl" ]; then
    grep -q 'getenv("AIRY_LOG_DIR")' "$_af1o_decl" || _af1o_bad="$_af1o_bad decl日志根未读AIRY_LOG_DIR"
    grep -q 'ctx->airy_home, "logs")' "$_af1o_decl" || _af1o_bad="$_af1o_bad decl日志根缺未导出回落"
else
    _af1o_bad="$_af1o_bad decl.c缺失"
fi
[ -f "$INSTALL" ] && {
    grep -q 'export AIRY_HOME' "$INSTALL" || _af1o_bad="$_af1o_bad airy-local转发未导出AIRY_HOME"
    grep -q 'stop_managed_procs' "$INSTALL" || _af1o_bad="$_af1o_bad 安装器未停managed进程"
    # fallback wrapper 不得再导出 LD_LIBRARY_PATH（会污染宿主 python 等子进程，
    # 与 agentrt-env.sh 的收敛契约相悖）；daemon 已自带 RPATH。
    _af1o_wrap="$(awk '/cat > .*\/bin\/airymaxrt.*<<EOF/{f=1} f{print} f&&/^EOF$/{exit}' "$INSTALL" 2>/dev/null)"
    case "$_af1o_wrap" in
        *'export LD_LIBRARY_PATH'*) _af1o_bad="$_af1o_bad wrapper仍导出LD_LIBRARY_PATH" ;;
    esac
}
[ -f "$_rt_lu" ] && {
    grep -q 'stop_residual_procs' "$_rt_lu" || _af1o_bad="$_af1o_bad 启动器未兜底清理残留"
    grep -q 'wait_managed_ready' "$_rt_lu" || _af1o_bad="$_af1o_bad 启动器未等待managed就绪"
    grep -q '^_ep_alive()' "$_rt_lu" || _af1o_bad="$_af1o_bad managed在线未走端点探活"
    grep -q 'AIRYRT_LAUNCH_EP_' "$_rt_lu" || _af1o_bad="$_af1o_bad managed等待未校验已声明片段"
    grep -q '_sup_activate "\$_c"' "$_rt_lu" || _af1o_bad="$_af1o_bad 复用态未激活离线CORE"
    grep -q '兜底清理完成' "$_rt_lu" || _af1o_bad="$_af1o_bad stop兜底清理未判成功"
}
_af1o_ep="$ROOT/daemons/providers/src/core/ep_health.c"
if [ -f "$_af1o_ep" ]; then
    grep -q 'if (deep && r.ok && p->model\[0\]' "$_af1o_ep" || \
        _af1o_bad="$_af1o_bad 端点深探未限定轻探通过"
    grep -q 'EP_PROBE_WARMUP_MS' "$ROOT/daemons/llm_d/src/svc.c" || \
        _af1o_bad="$_af1o_bad 端点首探未延迟避开启动窗口"
else
    _af1o_bad="$_af1o_bad ep_health.c缺失"
fi
_af1o_local=""
for _c in "$ROOT/../../tools/scripts/ops/bin/airy-local" \
          "$ROOT/../tools/scripts/ops/bin/airy-local" \
          "$ROOT/_tools/scripts/ops/bin/airy-local"; do
    [ -f "$_c" ] && { _af1o_local="$_c"; break; }
done
if [ -n "$_af1o_local" ]; then
    grep -q 'airy_local_model_yaml_sync' "$_af1o_local" || _af1o_bad="$_af1o_bad airy-local未同步model.yaml"
    grep -q 'config/install.env' "$_af1o_local" || _af1o_bad="$_af1o_bad airy-local未自锚定安装根"
else
    skip "AF1o airy-local 源树缺失（tools 未取料），跳过模型配置同步核对"
fi
if [ -z "$_af1o_bad" ]; then
    ok "AF1o 运行期修复锚点齐备（日志根/自锚定/清理托管/端点探活/就绪等待/配置同步）"
else
    bad "AF1o 运行期修复锚点缺失:$_af1o_bad"
fi

# AF2（V13.5）：supervisor_d 独立 target 且链接允许集为空——监管者零项目内库
# 链接，白名单条目存在（linkgate 的空值条目即 fail-closed 机器判据）。
_af2_bad=""
_wh="$ROOT/cmake/link-whitelist.txt"
# 白名单随仓入库：缺失即无输入，空允许集判据直接判红。
if [ -f "$_wh" ]; then
    grep -q '^supervisor_d:$' "$_wh" || _af2_bad="$_af2_bad 空允许集条目缺失"
else
    _af2_bad="$_af2_bad link-whitelist.txt 缺失"
fi
_sd="$ROOT/daemons/supervisor_d"
[ -f "$_sd/CMakeLists.txt" ] || _af2_bad="$_af2_bad supervisor_d CMakeLists 缺失"
# 源件在位性以 sources.cmake 为 SSoT 动态推导，防硬编码文件名随架构演进失真
_sd_srcs=$(sed -n '/set(SUPERVISOR_D_SOURCES/,/^)/p' "$_sd/modules/sources.cmake" \
    | grep -o 'src/[a-z_]*\.c')
[ -n "$_sd_srcs" ] || _af2_bad="$_af2_bad sources.cmake 源件清单缺失"
for _sf in $_sd_srcs; do
    [ -f "$_sd/$_sf" ] || _af2_bad="$_af2_bad $_sf 缺失"
done
if [ -z "$_af2_bad" ]; then
    ok "AF2 V13.5 supervisor_d 独立 target + 空允许集（零业务库链接机器判据）"
else
    bad "AF2 supervisor_d 边界失守:$_af2_bad"
fi

# AF3（V13.2）：gateway 按需激活接线——supactivate 源在位并登记 sources，
# svcdispatch unreachable 分支发起单向 activate 请求。
# 0.1.19 刀H：派发面迁出 products/gateway-dispatch，登记点随之移入产品件 CMake。
_af3_bad=""
_gw="$ROOT/gateway"
_af3_src="$(DISPATCH_FACE src/gateway_dispatch_supactivate.c)"
[ -f "$_af3_src" ] || _af3_bad="$_af3_bad supactivate.c 缺失"
grep -q 'gateway_dispatch_supactivate\.c' "$(DISPATCH_FACE CMakeLists.txt)" \
    || _af3_bad="$_af3_bad sources 未登记"
grep -q 'gateway_dispatch_sup_notify_activate' "$(DISPATCH_FACE src/gateway_dispatch_svcdispatch.c)" \
    || _af3_bad="$_af3_bad unreachable 分支未接线"
if [ -z "$_af3_bad" ]; then
    ok "AF3 V13.2 按需激活接线（supactivate 在位 + sources 登记 + unreachable 单向请求）"
else
    bad "AF3 激活接线断裂:$_af3_bad"
fi

# AF4：gateway_d 无 L2 端点防回归——resolve_ep 对 gateway 置空 sock（走进程
# 存活腿）；否则盲合成 gateway.sock 会使假死探测永不通过而误杀 CORE。
_af4_bad=""
_decl="$ROOT/daemons/supervisor_d/src/decl/decl.c"
grep -q '"gateway"' "$_decl" || _af4_bad="$_af4_bad gateway 置空分支缺失"
grep -q 'p->sock\[0\] = ' "$_decl" || _af4_bad="$_af4_bad sock 置空语义缺失"
if [ -z "$_af4_bad" ]; then
    ok "AF4 gateway 无端点口径防回归（resolve_ep 置空走进程存活腿，杜绝误杀）"
else
    bad "AF4 gateway 端点口径回归:$_af4_bad"
fi

# AF5：B13 一并清算的命名失实——`sd` 是 ServiceDiscovery 不是 systemd；
# 守护进程清单含 supervisor_d（治理面入册）。
_af5_bad=""
for _rd in "$ROOT/daemons/README_zh.md" "$ROOT/daemons/README.md"; do
    grep -q 'systemd' "$_rd" && _af5_bad="$_af5_bad $(basename "$_rd"):systemd残留"
done
grep -q 'supervisor_d' "$ROOT/daemons/README_zh.md" \
    || _af5_bad="$_af5_bad README_zh 缺 supervisor_d"
if [ -z "$_af5_bad" ]; then
    ok "AF5 命名更正留证（sd=ServiceDiscovery 零 systemd 失实；治理 daemon 入册）"
else
    bad "AF5 命名失实回归:$_af5_bad"
fi

section "AG" "DT-12 版本一致性（VERSION 唯一权威；源码/CMake/工作流零发布号副本）"

# 权威源：VERSION 经顶层 CMakeLists 注入 AIRYRT_VERSION；C 侧 SSoT 头
# commons/include/airyrt_version.h 只持漂移免疫 marker，不含真实发布号。
# 本组规则集与伞仓 Gate 17
# （tools/scripts/ci/quality/gates/version-consistency-check.sh）保持一致：
# 同一 7 宏集合、同型正则。本组为 agentrt 独立仓的自足判据——不依赖伞仓
# tools/，故可随 ctest 在 Linux/macOS/Windows 三端直跑。
_ag_ver=""
for _ag_c in "${AIRY_RT_VERSION_FILE:-}" "$ROOT/../VERSION" "$ROOT/agent-workload/VERSION" "$ROOT/VERSION"; do
    if [ -s "$_ag_c" ]; then _ag_ver="$_ag_c"; break; fi
done
[ -n "$_ag_ver" ] || _ag_ver="$ROOT/../VERSION"
_ag_ssot="$ROOT/commons/include/airyrt_version.h"
_ag_macros='AIRYRT_VERSION|AIRY_VERSION_STRING|AIRY_VERSION_MAJOR|AIRY_VERSION_MINOR|AIRY_VERSION_PATCH|GATEWAY_VERSION|AIRY_CLI_VERSION'

# AG1：VERSION 单行且形如 X.Y.Z（允许字母数字后缀，如 0.1.6a）
_ag1_bad=""
_ag1_raw=""
if [ ! -f "$_ag_ver" ]; then
    _ag1_bad="VERSION 缺失"
else
    _ag1_raw="$(tr -d '[:space:]' < "$_ag_ver")"
    [ "$(grep -c '' "$_ag_ver" 2>/dev/null || true)" = "1" ] || _ag1_bad="非单行"
    if [ -z "$_ag1_bad" ] \
        && ! printf '%s' "$_ag1_raw" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([A-Za-z0-9]+)?$'; then
        _ag1_bad="格式非法($_ag1_raw)"
    fi
fi
if [ -z "$_ag1_bad" ]; then
    ok "AG1 VERSION 唯一权威在位（单行 X.Y.Z: ${_ag1_raw}）"
else
    bad "AG1 VERSION 结构失守:$_ag1_bad"
fi

# AG2：C 侧 SSoT 头必须为漂移免疫 marker（源码内零发布号副本；非 CMake
# 构建时诚实报告「非发布版」，不伪造版本号）
if [ -f "$_ag_ssot" ] \
    && grep -Eq '^[[:space:]]*#[[:space:]]*define[[:space:]]+AIRYRT_VERSION[[:space:]]+"0\.0\.0-dev"' "$_ag_ssot"; then
    ok "AG2 C 侧 SSoT 头为漂移免疫 marker（结构上不可能漂移）"
else
    bad "AG2 SSoT 头漂移（源码内出现发布号副本）: $_ag_ssot"
fi

# AG3：全树 C/H 的 AgentRT 发布号宏不得 #define 为 X.Y.Z 字面量
# marker "0.0.0-dev" 尾部为 '-'（非引号/空白）而不匹配，天然豁免。
_ag3_hits="$(grep -rEn --include='*.c' --include='*.h' --exclude-dir=.git \
    "^[[:space:]]*#[[:space:]]*define[[:space:]]+(${_ag_macros})[[:space:]]+\"?[0-9]+\.[0-9]+\.[0-9]+[\"[:space:]]" \
    "$ROOT" 2>/dev/null || true)"
if [ -z "$_ag3_hits" ]; then
    ok "AG3 C/H 源码零发布号硬编码副本（注入面唯一）"
else
    bad "AG3 C/H 存在发布号副本:$(printf '\n%s' "$_ag3_hits")"
fi

# AG4：全树 CMake 不得 set(<*VERSION*> "X.Y.Z")
_ag4_hits="$(grep -rEn --include='CMakeLists.txt' --include='*.cmake' --exclude-dir=.git \
    "^[[:space:]]*set[[:space:]]*\([[:space:]]*[A-Za-z_]*VERSION[A-Za-z_]*[[:space:]]+\"?[0-9]+\.[0-9]+\.[0-9]+" \
    "$ROOT" 2>/dev/null || true)"
if [ -z "$_ag4_hits" ]; then
    ok "AG4 CMake 零版本号硬编码（一律从 VERSION 派生）"
else
    bad "AG4 CMake 存在版本硬编码:$(printf '\n%s' "$_ag4_hits")"
fi

# AG5：工作流 default:/VERSION: 不得含 vX.Y.Z 字面量（工具钉版如
# lizard==1.23.0、cosign v2.6.5 不在两条正则射程内，不误伤）
_ag5_hits=""
for _ag5_pat in \
    "^[[:space:]]*default:[[:space:]]*['\"]?v[0-9]+\.[0-9]+\.[0-9]+" \
    "^[[:space:]]*VERSION:[[:space:]]*['\"]?v?[0-9]+\.[0-9]+\.[0-9]+"; do
    _ag5_one="$(grep -rEn --include='*.yml' --include='*.yaml' "$_ag5_pat" \
        "$ROOT/.github/workflows" 2>/dev/null || true)"
    [ -n "$_ag5_one" ] && _ag5_hits="${_ag5_hits}${_ag5_hits:+$'\n'}${_ag5_one}"
done
if [ -z "$_ag5_hits" ]; then
    ok "AG5 工作流零版本号字面量（运行期从 VERSION 派生）"
else
    bad "AG5 工作流存在版本字面量:$(printf '\n%s' "$_ag5_hits")"
fi

# ── AH. daemons/scripts 质量门禁契约（L1: 在而不生效→接线, 游离→纳管） ──
section "AH" "L1 daemons/scripts 纳管（构建目录外置 + fail-closed + 单树契约）"

_ah_scripts="$ROOT/daemons/scripts"

# AH1：四脚本在位且语法有效
_ah1_bad=""
for _ah_f in ci.sh local-ci.sh static-analysis.sh verify-coverage.sh; do
    if [ ! -f "$_ah_scripts/$_ah_f" ]; then
        _ah1_bad="${_ah1_bad} $_ah_f(缺失)"
    elif ! bash -n "$_ah_scripts/$_ah_f" 2>/dev/null; then
        _ah1_bad="${_ah1_bad} $_ah_f(语法)"
    fi
done
if [ -z "$_ah1_bad" ]; then
    ok "AH1 四脚本在位且语法有效"
else
    bad "AH1 脚本缺失或语法错误:$_ah1_bad"
fi

# AH2：构建产物必须落在源码区之外（铁律）；历史违例路径零残留
_ah2_hits="$(grep -rnF --include='*.sh' --include='*.md' \
    -e 'AgentRT-build' -e 'PROJECT_ROOT' "$_ah_scripts" 2>/dev/null || true)"
if [ -z "$_ah2_hits" ]; then
    ok "AH2 零源码区内构建路径（构建目录外置契约）"
else
    bad "AH2 存在源码区内构建路径:$(printf '\n%s' "$_ah2_hits")"
fi

# AH3：fail-closed 契约在位（cppcheck error-exitcode / ctest 零吞错 / awk 数值比较）
_ah3_bad=""
if ! grep -qF -- '--error-exitcode=1' "$_ah_scripts/ci.sh"; then
    _ah3_bad="${_ah3_bad} ci.sh(无error-exitcode)"
fi
if ! grep -qF -- '--error-exitcode=1' "$_ah_scripts/local-ci.sh"; then
    _ah3_bad="${_ah3_bad} local-ci.sh(无error-exitcode)"
fi
if grep -Eq 'ctest[^#]*\|\|' "$_ah_scripts/local-ci.sh"; then
    _ah3_bad="${_ah3_bad} local-ci.sh(ctest吞错)"
fi
if grep -rqF 'bc -l' "$_ah_scripts"; then
    _ah3_bad="${_ah3_bad} 残留bc依赖"
fi
if [ -z "$_ah3_bad" ]; then
    ok "AH3 fail-closed 契约在位（error-exitcode/ctest 零吞错/awk 数值比较）"
else
    bad "AH3 fail-closed 契约破缺:$_ah3_bad"
fi

# AH4：单一构建树契约（cmake 源=agentrt 根，零逐模块/daemons 独立配置残留）
_ah4_bad=""
for _ah_f in ci.sh local-ci.sh; do
    grep -qF 'cmake "${AGENTRT_ROOT}"' "$_ah_scripts/$_ah_f" \
        || _ah4_bad="${_ah4_bad} $_ah_f(非单树配置)"
done
_ah4_hits="$(grep -rnE 'cmake +"\$\{(BACKS_DIR|BACKS_ROOT|module_dir)' \
    --include='*.sh' "$_ah_scripts" 2>/dev/null || true)"
[ -n "$_ah4_hits" ] && _ah4_bad="${_ah4_bad} 逐模块配置残留:$(printf '\n%s' "$_ah4_hits")"
if [ -z "$_ah4_bad" ]; then
    ok "AH4 单一构建树契约（cmake 源=agentrt 根）"
else
    bad "AH4 单树契约破缺:$_ah4_bad"
fi

# AH5：构建目录默认源码区外（AIRYRT_BUILD_ROOT 可覆盖）
_ah5_missing=""
for _ah_f in ci.sh local-ci.sh static-analysis.sh verify-coverage.sh; do
    grep -qF 'AIRYRT_BUILD_ROOT:-${HOME}/.cache/agentrt/daemons' \
        "$_ah_scripts/$_ah_f" || _ah5_missing="${_ah5_missing} $_ah_f"
done
if [ -z "$_ah5_missing" ]; then
    ok "AH5 构建目录默认源码区外（AIRYRT_BUILD_ROOT 可覆盖）"
else
    bad "AH5 构建目录外置缺失:$_ah5_missing"
fi

# AH6：scripts README 与脚本契约同步
_ah6_bad=""
grep -qF 'AIRYRT_BUILD_ROOT' "$_ah_scripts/README.md" \
    || _ah6_bad="${_ah6_bad} README缺AIRYRT_BUILD_ROOT"
grep -qF 'fail-closed' "$_ah_scripts/README.md" \
    || _ah6_bad="${_ah6_bad} README缺fail-closed语义"
if [ -z "$_ah6_bad" ]; then
    ok "AH6 scripts README 与脚本契约同步"
else
    bad "AH6 README 契约漂移:$_ah6_bad"
fi

# AI1：CI YAML 全量可解析（裸标量含 ": " 使 GitHub 判定 workflow 非法，
# 每次 push 产生 startup_failure 秒败且 dispatch 不可用）
_ai_bad=""
_ai_n=0
for _ai_f in "$ROOT"/.github/workflows/*.yml "$ROOT"/.github/actions/*/action.yml; do
    [ -f "$_ai_f" ] || continue
    _ai_n=$((_ai_n + 1))
    if ! _ai_err="$(python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$_ai_f" 2>&1)"; then
        _ai_bad="${_ai_bad} ${_ai_f#"$ROOT"/}:$(printf '%s' "$_ai_err" | tail -n 1)"
    fi
done
[ "$_ai_n" -gt 0 ] || _ai_bad="$_ai_bad 未找到任何CI YAML"
if [ -z "$_ai_bad" ]; then
    ok "AI1 CI YAML 全量可解析（workflow+action）"
else
    bad "AI1 YAML 解析失败:$_ai_bad"
fi

# ── AJ. L1 注册面 SSoT（孤儿 tests/CMakeLists 归零 + EXISTS 守卫须指真实路径） ──
section "AJ" "L1 注册面 SSoT（孤儿纳管 + 死路径 fail-closed + 构建目录守卫零残留）"

# AJ1：每个 tests/CMakeLists.txt 必须被父级 add_subdirectory(tests) 引用，
# 注册面单一权威，禁止双源残留
_aj1_bad=""
while IFS= read -r _aj_t; do
    _aj_d=$(dirname "$(dirname "$_aj_t")")
    grep -Eq 'add_subdirectory\(tests\b' "$_aj_d/CMakeLists.txt" 2>/dev/null \
        || _aj1_bad="${_aj1_bad} ${_aj_t#"$ROOT"/}"
done < <(find "$ROOT" -type f -path '*/tests/CMakeLists.txt' -not -path '*/.git/*')
if [ -z "$_aj1_bad" ]; then
    ok "AJ1 零孤儿 tests/CMakeLists.txt（注册面单一权威）"
else
    bad "AJ1 存在孤儿注册面:$_aj1_bad"
fi

# AJ2：CMakeLists 中以字面路径守卫的 if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/x")
# 必须指向真实存在的文件/目录；死路径=终身静默跳过，缺席须 fail-closed
_aj2_bad=""
while IFS= read -r _aj_l; do
    _aj_f="${_aj_l%%:*}"
    _aj_rest="${_aj_l#*:}"
    while [[ "$_aj_rest" =~ \$\{CMAKE_CURRENT_SOURCE_DIR\}/([^\"]+) ]]; do
        _aj_p="${BASH_REMATCH[1]}"
        _aj_rest="${_aj_rest#*"${BASH_REMATCH[0]}"}"
        case "$_aj_p" in *'${'*) continue ;; esac
        [ -e "$(dirname "$_aj_f")/$_aj_p" ] \
            || _aj2_bad="${_aj2_bad} ${_aj_p}(缺席)"
    done
done < <(grep -rn --include=CMakeLists.txt \
    -F 'if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/' "$ROOT" | grep -v '/\.git/')
if [ -z "$_aj2_bad" ]; then
    ok "AJ2 字面 EXISTS 守卫路径全量在位（零死脚手架）"
else
    bad "AJ2 死 EXISTS 守卫:$_aj2_bad"
fi

# AJ3：禁止以构建目录对象为条件的链接注入（同一源码随构建目录状态产生
# 不同配置产物，属构建非确定性；LTO 符号问题应以编译单元手段系统解决）
_aj3_hits="$(grep -rn --include=CMakeLists.txt \
    -F 'if(EXISTS "${CMAKE_BINARY_DIR}' "$ROOT" | grep -v '/\.git/' || true)"
if [ -z "$_aj3_hits" ]; then
    ok "AJ3 零构建目录 EXISTS 注入（链接输入确定性契约）"
else
    bad "AJ3 构建目录守卫注入残留:$(printf '\n%s' "$_aj3_hits")"
fi

section "SC" "C-15 gate:ci 跨仓 [SC] 契约头 sha256 与 agent-linux 侧逐字节一致"

# 反例先行：门禁自己的比较逻辑必须先证明能红（漂移 / 缺失两种注入），
# 判不红说明判据退化，此时后面的「全量一致」结论不可信。
_sc_st_log="$TMP/sc_selftest.log"
bash "$ROOT/scripts/gate_ssot_headers.sh" selftest >"$_sc_st_log" 2>&1
case $? in
    0) ok "SC0 [SC] 门禁自证：漂移与缺失均判红" ;;
    2) skip "SC0 [SC] 门禁自证：无 [SC] 头可注入（$(tail -1 "$_sc_st_log")）" ;;
    *) bad "SC0 [SC] 门禁自证失败：$(tail -1 "$_sc_st_log")" ;;
esac

_sc_log="$TMP/sc_headers.log"
bash "$ROOT/scripts/gate_ssot_headers.sh" >"$_sc_log" 2>&1
case $? in
    0) ok "SC1 [SC] 契约头全量逐字节一致（$(sed -n 's/^\[gate:ci\] \[SC\] headers: //p' "$_sc_log" | tail -1)）" ;;
    2) skip "SC1 缺 agent-linux kernel UAPI 源树（AIRY_SC_HEADER_SRC 未指向），跨仓比对跳过" ;;
    *) bad "SC1 [SC] 契约头漂移:$(sed -n 's/^  \[FAIL\] //p' "$_sc_log" | tr '\n' ' ')" ;;
esac

section "TD" "D-14 TUI 执行面收口（判据①零 agent.run / 判据⑤布局不存正文）"

_TD_STORE="$TUI_SRC/src/app/session_store.rs"
if [ -z "$TUI_SRC" ] || [ ! -d "$TUI_SRC/src" ]; then
    skip "TD0 TUI 源树缺失（AIRY_GATE_TUI_SRC 未指向），D-14 执行面判据跳过"
else
    _td_run="$(grep -rn -F '"agent.run"' "$TUI_SRC/src" --include='*.rs' 2>/dev/null || true)"
    if [ -z "$_td_run" ]; then
        ok "TD1 TUI 零 agent.run（执行语义唯一入口 task.submit，判据①）"
    else
        bad "TD1 TUI 重新直发 agent.run:$(printf '\n%s' "$_td_run")"
    fi

    _td_dto="$(sed -n '/^struct TabDto {/,/^}/p' "$_TD_STORE" 2>/dev/null)"
    if [ -n "$_td_dto" ] && printf '%s\n' "$_td_dto" | grep -q 'conv' \
        && ! printf '%s\n' "$_td_dto" | grep -q 'messages'; then
        ok "TD2 sessions.json 只存布局（TabDto 仅 title/conv，正文权威在 mem_d，判据⑤）"
    else
        bad "TD2 会话布局回退为存正文（session_store.rs 缺失或 TabDto 重新携带 messages）"
    fi
fi

section "VD" "版本自证：install.sh / install.ps1 / latest 启动器兜底版本与 VERSION 一致"

_vd_src=""
for _vd_c in "${AIRY_RT_VERSION_FILE:-}" "$ROOT/../VERSION" "$ROOT/agent-workload/VERSION" "$ROOT/VERSION"; do
    if [ -s "$_vd_c" ]; then _vd_src="$_vd_c"; break; fi
done
_vd_ver="$(tr -d '[:space:]' < "${_vd_src:-$ROOT/../VERSION}" 2>/dev/null || true)"
_vd_fb="$(sed -n 's/^AIRY_VERSION="\${AIRY_VERSION:-\(v[0-9][0-9.]*\)}"$/\1/p' "$INSTALL" 2>/dev/null | head -1)"
if [ -z "$_vd_ver" ]; then
    skip "VD0 VERSION 文件缺失，版本自证跳过"
elif [ -z "$_vd_fb" ]; then
    bad "VD1 install.sh 未找到 AIRY_VERSION 兜底赋值行（curl|bash 场景无版本来源）"
elif [ "v$_vd_ver" = "$_vd_fb" ]; then
    ok "VD1 install.sh 兜底版本 ${_vd_fb} 与 VERSION 一致"
else
    bad "VD1 install.sh 兜底版本 ${_vd_fb} 落后于 VERSION v${_vd_ver}（curl|bash 会装旧版）"
fi

# VD2：Windows 一键安装同一缺陷面（0.1.21-R07）。ps1 兜底落后会让
# PowerShell 用户装到旧版，且与 sh 面版本口径分叉。
_vd_ps1="$(sed -n 's/^[[:space:]]*else { "\(v[0-9][0-9.]*\)" }$/\1/p' "$INSTALL_PS1" 2>/dev/null | head -1)"
if [ -z "$_vd_ver" ]; then
    skip "VD2 install.ps1 版本自证跳过（VERSION 缺失）"
elif [ -z "$_vd_ps1" ]; then
    bad "VD2 install.ps1 未找到版本兜底赋值行（iwr|iex 场景无版本来源）"
elif [ "v$_vd_ver" = "$_vd_ps1" ]; then
    ok "VD2 install.ps1 兜底版本 ${_vd_ps1} 与 VERSION 一致"
else
    bad "VD2 install.ps1 兜底版本 ${_vd_ps1} 与 VERSION v${_vd_ver} 不一致"
fi

# VD3：latest/airymaxrt 是 release 通道分发的第三副本，版本必须读
# install.env / 包根 VERSION，禁止硬编码字面量（否则升降级口径再次分叉）。
_vd_lit="$(grep -oE '"v[0-9]+\.[0-9]+\.[0-9]+"' "$LATEST_RT" 2>/dev/null | head -1)"
if [ ! -f "$LATEST_RT" ]; then
    skip "VD3 latest/airymaxrt 缺失，跳过"
elif [ -n "$_vd_lit" ]; then
    bad "VD3 latest/airymaxrt 存在硬编码版本字面量 ${_vd_lit}（应读 install.env/VERSION）"
elif grep -q '\.\./VERSION' "$LATEST_RT" 2>/dev/null; then
    ok "VD3 latest/airymaxrt 版本取自 install.env/VERSION（无硬编码字面量）"
else
    bad "VD3 latest/airymaxrt 未发现包根 VERSION 兜底读取"
fi

# VD4：自托管工具链落包自证（0.1.21-R06）——函数必须在组装链上被调用，
# 且行为双向正确：齐全放行、缺可执行/缺清单必须失败。
_vd_pk=""
for _c in "$ROOT/_tools/scripts/ci/release/lib-package.sh" \
          "$ROOT/../tools/scripts/ci/release/lib-package.sh" \
          "$ROOT/../../tools/scripts/ci/release/lib-package.sh"; do
    [ -f "$_c" ] && { _vd_pk="$_c"; break; }
done
if [ -z "$_vd_pk" ]; then
    skip "VD4 未找到 lib-package.sh（tools 仓不在门禁视野内）"
elif ! grep -q 'if ! pkg_verify_ops_assets "\$out"' "$_vd_pk" 2>/dev/null; then
    bad "VD4 pkg_assemble_full 未调用 pkg_verify_ops_assets（缺件包仍可出库）"
elif bash -c '
    set -euo pipefail
    . "$1"
    out="$2"
    mkdir -p "$out/share/ops/bin" "$out/share/ops/lib" "$out/share/ops/templates"
    : > "$out/share/ops/bin/airy-local"; chmod +x "$out/share/ops/bin/airy-local"
    for f in llama-pin.list llama-models.list llama-models-curated.list \
             permission_rules.yaml secrets.env.example; do
        : > "$out/share/ops/templates/$f"
    done
    : > "$out/share/ops/lib/platform.sh"
    pkg_verify_ops_assets "$out" >/dev/null || { echo "正向：齐全件被拒"; exit 1; }
    chmod -x "$out/share/ops/bin/airy-local"
    pkg_verify_ops_assets "$out" >/dev/null 2>&1 && { echo "反向：缺可执行仍放行"; exit 1; }
    chmod +x "$out/share/ops/bin/airy-local"
    rm -f "$out/share/ops/templates/llama-pin.list"
    pkg_verify_ops_assets "$out" >/dev/null 2>&1 && { echo "反向：缺 pin 清单仍放行"; exit 1; }
    : > "$out/share/ops/templates/llama-pin.list"
    rm -f "$out/share/ops/templates/llama-models-curated.list"
    pkg_verify_ops_assets "$out" >/dev/null 2>&1 && { echo "反向：缺模型优化清单仍放行"; exit 1; }
    exit 0
' _ "$_vd_pk" "$TMP/vd4" >/dev/null 2>&1; then
    ok "VD4 落包自证双向正确（缺 airy-local / pin 清单 / 模型优化清单均 fail-closed）"
else
    bad "VD4 落包自证双向失败（缺件包可出库）"
fi

section "N7" "N-7 轮次终止契约（stop_reason 单一事实源：库→守护→TUI 三面同名，硬上限已删）"

_rs_hdr="$ROOT/commons/include/airy_run_stream.h"
if grep -q '#define AIRY_RS_K_STOP_REASON  "stop_reason"' "$_rs_hdr" 2>/dev/null; then
    ok "N7-1 停止原因键名收口 commons/include/airy_run_stream.h（AIRY_RS_K_STOP_REASON）"
else
    bad "N7-1 运行流契约缺 AIRY_RS_K_STOP_REASON（键名无单一事实源）"
fi

_exec="$ROOT/daemons/agent_d/src/run/agent_run_exec_tail.c"
_n7_emit="$(grep -c 'AIRY_RS_K_STOP_REASON' "$_exec" 2>/dev/null || true)"
if [ "${_n7_emit:-0}" -ge 2 ]; then
    ok "N7-2 run_end 与 error 两帧均下发 stop_reason（${_n7_emit} 处）"
else
    bad "N7-2 终态帧下发点不足 2 处（run_end/error 至少各一，实测 ${_n7_emit:-0}）"
fi

if [ -n "${TUI_SRC:-}" ] && [ -d "$TUI_SRC/src" ]; then
    if grep -rq 'stop_reason' "$TUI_SRC/src" 2>/dev/null; then
        ok "N7-3 TUI 消费 stop_reason（停止原因可呈现，非零反馈）"
    else
        bad "N7-3 TUI 未消费 stop_reason（用户侧仍表现为无原因停住）"
    fi
else
    skip "N7-3 TUI 源树不可见，消费面判据跳过"
fi

# 硬上限删除：默认续跑至完成，32 轮编译期常量不得复活（仅安全阀可留）。
if grep -rqE 'ROUNDS_HARD|_ROUNDS_MAX' "$ROOT/daemons/agent_d/src" 2>/dev/null; then
    bad "N7-4 轮次硬上限常量仍存在（与「续跑至完成」口径冲突）"
else
    ok "N7-4 轮次硬上限常量零命中（续跑策略由 stop_reason 三条件裁决）"
fi

section "N8" "N-8 Subagent 接入运行链（工具注册 / 分派 / 深度并发配置化 / 单测）"

_pol="$ROOT/daemons/agent_d/src/run/agent_sub_policy.h"
# 工具名既要收口为常量，又必须符合 Provider function.name 正则
# ^[a-zA-Z0-9_-]+$：越界字符（如点号）会让整套 tools 被 400 拒收，
# agent.run 直接失败（实机复现）。
if grep -qE '#define AGENT_SUB_TOOL "[A-Za-z0-9_-]+"' "$_pol" 2>/dev/null; then
    ok "N8-1 委派工具名收口 subagent_spawn，且符合 Provider function.name 正则"
else
    bad "N8-1 委派工具名未收口或含 Provider 拒绝字符（agent.run 会整体 400）"
fi

_loop_cat="$ROOT/daemons/agent_d/src/run/agent_run_loop_catalog.c"
if grep -q 'run_cat_add(r->catalog, AGENT_SUB_TOOL' "$_loop_cat" 2>/dev/null; then
    ok "N8-2 工具目录注册 subagent_spawn（模型可见可调）"
else
    bad "N8-2 工具目录未注册 subagent_spawn（委派仍为库内孤岛）"
fi

_loop_tc="$ROOT/daemons/agent_d/src/run/agent_run_loop_toolcall.c"
if grep -q 'sub_is_tool(c->tname)' "$_loop_tc" 2>/dev/null; then
    ok "N8-3 工具循环按 sub_is_tool 分派（全等判据单点）"
else
    bad "N8-3 工具循环未分派 subagent（注册了也走不到）"
fi

if grep -q 'AGENT_SUB_ENV_DEPTH' "$ROOT/daemons/agent_d/src/run/agent_sub_policy.c" 2>/dev/null \
   && grep -q 'AGENT_SUB_ENV_CONC' "$ROOT/daemons/agent_d/src/run/agent_sub_policy.c" 2>/dev/null; then
    ok "N8-4 深度与并发上限走环境（AIRY_SUBAGENT_MAX_DEPTH/CONC），非编译期常量"
else
    bad "N8-4 深度/并发上限未配置化（仍为编译期常量）"
fi

if grep -q 'sub_enter()' "$ROOT/daemons/agent_d/src/run/agent_run_sub.c" 2>/dev/null; then
    ok "N8-5 生命周期 sub_enter/sub_leave 成对（预算与上限随任务回收）"
else
    bad "N8-5 缺 sub_enter 生命周期（预算泄漏、上限不可回收）"
fi

if grep -q 'test_sub_policy.c' "$ROOT/daemons/agent_d/tests/CMakeLists.txt" 2>/dev/null; then
    ok "N8-6 委派判据单测纳入构建（test_sub_policy）"
else
    bad "N8-6 委派判据无单测（回归无护栏）"
fi

# 严格模式（CI 发布门禁）：skip 计为失败，仅白名单中的结构性缺席可放行。
# 白名单只收「外部树不在取料面」的判据；取料面内的缺席一律判红。
if [ "${AIRY_GATE_STRICT:-0}" = "1" ] && [ "$SKIP" -gt 0 ]; then
    while IFS= read -r _s; do
        case "$_s" in
            "P4 未收到 AIRY_GATE_BUILD_DIR"*) ;;
            "P5 未收到 AIRY_GATE_BUILD_DIR"*) ;;
            "T6 判据6 console 仓未检出"*) ;;
            "SC1 缺 agent-linux kernel UAPI 源树"*) ;;
            *) bad "严格模式：非预期跳过 [$_s]" ;;
        esac
    done <"$TMP/skip.log"
fi

printf '\n门禁汇总: PASS=%d FAIL=%d SKIP=%d\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
    printf '  [GATE] WS-9 社区六类问题修复发布门禁未通过（方案 §4.9 / 9.8）\n'
    exit 1
fi
printf '  [GATE] WS-9 发布门禁全绿（9.1~9.11 判据）\n'
exit 0
