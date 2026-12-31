#!/usr/bin/env bash
# verify-macos-clean-host.sh — macOS 干净真机核验
#
# 背景：发布出口的最后真机核验项 = "macOS 干净真机 daemon 群可启"。
#   - 托管 macos runner 为一次性干净 VM，是"干净机"的最强 CI 代理；
#   - 本脚本在 macOS host 上复刻 e2e-clean-room 语义：install.sh
#     --from-file 离线安装打包产物 → 完整启动器拉起 daemon 群 →
#     gateway TCP 探测 → airy_cli /daemons 冒烟（online N/N）。
#   - 与 Linux e2e 不同点：macOS 系统 bash 为 3.2，无 GNU coreutils
#     （sha256sum/seq/readlink -f 均缺失），安装器/启动器/本脚本全部
#     走 shasum -a 256 与 bash 内建。
#
# 判定语义（fail-closed，stdout 为断言面）：
#   阶段 1  离线安装：install.sh --from-file <tarball>，相邻 .sha256
#           先行 shasum -a 256 -c 校验（macOS 无 sha256sum）。
#   阶段 2  完整启动器就位：install.sh 部署 bin/airymaxrt（thin）；管理
#           命令首用会联网拉取 full（latest/airymaxrt）。干净机无网络时
#           由调用方预置 $AH/bin/airymaxrt-full（本脚本第 4 参）。
#   阶段 3  daemon 群拉起：非交互执行完整启动器默认流程（守护进程群
#           就绪 → 前端）。stdin 以命名管道保持打开，启动器前台会话
#           不因 EOF 退出；就绪后由本脚本另行发起 gateway/CLI 探测。
#   阶段 4  gateway TCP：按 run/gateway.port（缺省 2027）探测。
#   阶段 5  CLI 冒烟：$AH/bin/airy_cli -p /daemons，断言 gateway online、
#           无 offline、online N==M 且 M>0。
#   阶段 6  安装树自证：status --json 报出的每个二进制（name/size/sha256/
#           version）与磁盘实际字节逐项一致，bin_drift 归零——防"清单一套、
#           文件另一套"的静默腐坏（§33.3 #20）。
#   阶段 7  收尾：TERM 启动器 → EXIT trap 回收 daemon 群。
#
# 用法：verify-macos-clean-host.sh <install.sh> <tarball> [airymaxrt-full]
#   第三参存在时预置到 $AH/bin/airymaxrt-full（离线自举）。
# 退出码：0=全链通过；非 0=阶段失败。
set -Eeuo pipefail

# ERR 面包屑（rc4-5 arm 腿实证：静默死零自定义 annotation → 死点不可见）。
# set -E 让 trap 进入函数；_EXPECTED 由 fail()/有意 exit 置 1 抑制噪音。
_EXPECTED=""
_on_err() {
    local _rc=$?
    [ -n "$_EXPECTED" ] && return 0
    printf '::error::verify died at line %s rc=%s cmd: %s\n' \
        "$LINENO" "$_rc" "$BASH_COMMAND" >&2
}
trap _on_err ERR

INSTALLER="${1:?usage: verify-macos-clean-host.sh <install.sh> <tarball> [airymaxrt-full]}"
TARBALL="${2:?usage: verify-macos-clean-host.sh <install.sh> <tarball> [airymaxrt-full]}"
FULL="${3:-}"
AH="$HOME/.airymaxrt"

fail() { echo "::error::$*" >&2; exit 1; }
info() { echo "  -- $*"; }

# GitHub 匿名证据通道：job log 需 admin，check-run annotation 匿名 API
# 可读；但每 step 上限 10 条，逐行 ::error:: 在长日志下被静默截断
# （rc4-3 实证仅见 3 条）。dump_file 把文件内容分段、换行编码为 %0A，
# 以多行 message 单条 annotation 输出。硬约束：
#   - annotation message 上限 4000 字符：段原始 1100B × 最坏 3 倍编码
#     （%25/%0A）+ 标题 < 4K 安全余量；
#   - 标题 printf 不得带 \n：::error:: command 行以行尾为界，标题提前
#     换行会把段内容抛到普通 job log（匿名不可读），message 成空壳
#     （rc4-4 x86 实证）；
#   - 超出 9 段配额的文件只取尾部——调用方必须把核心证据放文件尾部
#     （rc10 实证"死点总在尾部"不成立：launcher/airymaxrt 日志置于 EV
#     头部被保尾策略整体挤丢，而那正是定案死因的关键证据）。
#   - macOS bash 3.2 在 C locale 下把紧随变量名的多字节字节并入变量名
#     （`$var（` → unbound variable），set -u 展开错误直死且不过 ERR
#     trap——"零 annotation 静默死"的机理本体（rc4-6 双腿实证）。规则：
#     变量名紧随非 ASCII 字符时必须 ${var} 显式定界。
_ann_seq=0
_ann_seg=1100
dump_file() { # dump_file <title> <file>
    _title="$1"; _file="$2"
    if [ ! -s "$_file" ]; then
        [ "$_ann_seq" -lt 9 ] || return 0
        _ann_seq=$((_ann_seq + 1))
        printf '::error::%d) %s: <空>\n' "$_ann_seq" "$_title"
        return 0
    fi
    _sz="$(wc -c <"$_file" 2>/dev/null | tr -d ' ')"
    _off=0; _part=0; _hdr=""
    if [ "$_sz" -gt "$((_ann_seg * 9))" ]; then
        _off=$((_sz - _ann_seg * 9))
        _hdr="[尾部 $((_ann_seg * 9))B] "
    fi
    while [ "$_off" -lt "$_sz" ] && [ "$_ann_seq" -lt 9 ]; do
        _ann_seq=$((_ann_seq + 1)); _part=$((_part + 1))
        printf '::error::%d) %s %s[段%d] bytes %d-%d / 共%s: ' \
            "$_ann_seq" "$_title" "$_hdr" "$_part" "$_off" "$((_off + _ann_seg))" "$_sz"
        tail -c +"$((_off + 1))" "$_file" 2>/dev/null | head -c "$_ann_seg" \
            | LC_ALL=C tr -d '\r' \
            | LC_ALL=C sed 's/%/%25/g' \
            | LC_ALL=C awk '{ ORS=""; print $0 "%0A" }'
        printf '\n'
        _off=$((_off + _ann_seg))
    done
    [ "$_part" -gt 0 ] || info "（annotation 配额已尽，未 dump: ${_title}）"
}

[ -f "$INSTALLER" ] || fail "install.sh 不存在: $INSTALLER"
[ -f "$TARBALL" ] || fail "tarball 不存在: $TARBALL"
[ "$(uname -s 2>/dev/null)" = "Darwin" ] || fail "本脚本须在 macOS 宿主执行（当前 $(uname -srm)）"

# ─── 阶段 0：宿主出证 ─────────────────────────────────────────────────────
info "宿主: $(uname -srm) | bash $BASH_VERSION | sw_vers: $(sw_vers -productVersion 2>/dev/null || echo '?')"

# ─── 阶段 1：离线安装 ─────────────────────────────────────────────────────
if [ -f "${TARBALL}.sha256" ]; then
    info "sha256 校验（shasum -a 256 -c）"
    ( cd "$(dirname "$TARBALL")" && shasum -a 256 -c "$(basename "${TARBALL}.sha256")" >/dev/null ) \
        || fail "tarball sha256 校验失败"
fi
info "离线安装: $(basename "$TARBALL")"
# 隔离测试环境：确保无历史残留（托管 runner 每次全新，幂等兜底）
rm -rf "$AH"
mkdir -p "$AH/logs" 2>/dev/null || true
# 安装输出全程捕获：失败时经 annotation 通道出证（job log 需 admin）。
IOUT="$AH/logs/install.out"
if bash "$INSTALLER" --from-file "$TARBALL" >"$IOUT" 2>&1; then
    tail -n 3 "$IOUT" | sed 's/^/    /' || true
else
    _irc=$?
    dump_file "install.sh --from-file 失败（rc=${_irc}）stdout+stderr" "$IOUT"
    { echo "宿主: $(uname -srm) | bash $BASH_VERSION"
      echo "tarball: ${TARBALL}（$(wc -c <"$TARBALL" 2>/dev/null | tr -d ' ') bytes）"
      echo "-- tar 清单（前 120 项）--"
      tar -tzf "$TARBALL" 2>&1 | head -120
    } >"$AH/logs/install.toc" 2>&1 || true
    dump_file "tarball 清单" "$AH/logs/install.toc"
    fail "install.sh --from-file 失败（rc=${_irc}，证据见 annotation）"
fi
for f in "$AH/bin/airy_cli" "$AH/bin/airymaxrt"; do
    [ -e "$f" ] || fail "安装产物缺失: $f"
done
info "安装产物齐备: $AH"

# ─── 阶段 2：完整启动器就位 ───────────────────────────────────────────────
if [ -n "$FULL" ] && [ -f "$FULL" ]; then
    # 离线自举：thin 管理命令联网拉取 full 的对象即此物，跳过网络
    cp -f "$FULL" "$AH/bin/airymaxrt-full" 2>/dev/null || true
    chmod 755 "$AH/bin/airymaxrt-full" 2>/dev/null || true
fi
if [ ! -x "$AH/bin/airymaxrt-full" ]; then
    info "airymaxrt-full 缺失，尝试经 thin 联网自举（doctor）…"
    bash "$AH/bin/airymaxrt" doctor >/dev/null 2>&1 || true
fi
[ -x "$AH/bin/airymaxrt-full" ] || fail "完整启动器不可用（airymaxrt-full）"

# ─── 阶段 3：daemon 群拉起（完整启动器默认流程）─────────────────────────
info "拉起 daemon 群（完整启动器默认流程，健康等待含 gateway）"
CTRL="$AH/tmp/clean-host-ctrl.$$"
mkdir -p "$AH/tmp" 2>/dev/null || true
rm -f "$CTRL"; mkfifo "$CTRL" 2>/dev/null || true
# FIFO 创建失败时 exec 9<> 会在 set -e 下静默死（无 annotation 出证）
[ -p "$CTRL" ] || fail "mkfifo 失败: $CTRL"
# 保持 stdin 写端打开：非 TTY 前端（airy_cli -p）读 stdin，EOF 会让会话退出。
# 注意必须以读写方式（<>）打开 FIFO：只写（>）会在无读者时阻塞 exec，而
# 读者（启动器）要等本行返回后才启动——互相等待死锁。
exec 9<>"$CTRL"
LOGF="$AH/logs/clean-host.out"
mkdir -p "$AH/logs" 2>/dev/null || true
# AIRYRT_TERM_LOG=verbose：launcher 文档化排障开关（默认 quiet 时 INFO 只写
# airymaxrt.log 不进 stderr）。核验场景要求启动时序全量可见——stdout+stderr
# 合流 LOGF 后，死点（set -e 静默退出等）可精确到条目级。
AIRYRT_TERM_LOG=verbose bash "$AH/bin/airymaxrt-full" <"$CTRL" >"$LOGF" 2>&1 &
L_PID=$!
# 关闭子进程读端之外的引用；写端 fd9 保持打开
sleep 2

# ─── 阶段 4：gateway TCP 探测 ─────────────────────────────────────────────
GWP=""
if [ -s "$AH/run/gateway.port" ]; then
    GWP="$(sed -n '1s/[^0-9]//gp' "$AH/run/gateway.port" 2>/dev/null | head -1)"
fi
GWP="${GWP:-2027}"
_GW_OK=0
_i=0
# macOS bash 3.2（Apple 构建）禁用了 /dev/tcp 网络重定向（恒报
# "No such file or directory"；双腿实测：gateway_d 存活且健康
# 检查持续、total_req=0 证明零连接到达，120s 探测全败纯因探测手段）。
# macOS 自带 nc(1)，优先 nc -z；无 nc 再回退 /dev/tcp（Linux bash 语义）。
_HAVE_NC=0
command -v nc >/dev/null 2>&1 && _HAVE_NC=1
# 启动器先死则探测无意义：空等到 120 轮只会把日志刷满停机尾行。
# 早退保留探测时刻，避免把「启动期就死」误记为「起来后又不可达」。
_DEAD_AT=""
while [ "$_i" -lt 120 ]; do
    if ! kill -0 "$L_PID" 2>/dev/null; then
        _DEAD_AT="$_i"
        break
    fi
    if [ -s "$AH/run/gateway.port" ]; then
        _gp="$(sed -n '1s/[^0-9]//gp' "$AH/run/gateway.port" 2>/dev/null | head -1)"
        [ -n "$_gp" ] && GWP="$_gp"
    fi
    if [ "$_HAVE_NC" = "1" ]; then
        if nc -z -w 1 127.0.0.1 "$GWP" >/dev/null 2>&1; then
            _GW_OK=1; break
        fi
    elif (exec 3<>"/dev/tcp/127.0.0.1/$GWP") 2>/dev/null; then
        exec 3>&- 3<&- 2>/dev/null || true
        _GW_OK=1; break
    fi
    _i=$((_i + 1))
    sleep 1
done
if [ "$_GW_OK" != "1" ]; then
    # 取证：launcher 存活/退出态（含 wait rc）→ 单一证据文件 → annotation
    # 分段通道（job log 需 admin，annotation 匿名可读；逐行 ::error:: 受
    # 10 条上限截断——故走 dump_file 多行 message）。
    if kill -0 "$L_PID" 2>/dev/null; then
        L_STATE="仍存活（PID ${L_PID}）——非 set -e 退出"
    else
        # wait 非 0 rc 不得触发 set -e（否则取证分支自身
        # 被 set -e 杀死，EV 未生成、dump 未输出，仅剩 runner 默认标注）
        L_RC=0
        wait "$L_PID" 2>/dev/null || L_RC=$?
        L_STATE="已退出（PID ${L_PID}, rc=${L_RC}）——set -e 静默终止嫌疑"
    fi
    EV="$AH/logs/clean-host-evidence.txt"
    {
        echo "== logs/ 目录 =="
        ls -la "$AH/logs" 2>/dev/null || true
        echo "== run/ 目录 =="
        ls -la "$AH/run" 2>/dev/null || true
        echo "== gateway_d.out 尾部 30 行 =="
        tail -n 30 "$AH/logs/gateway_d.out" 2>/dev/null || true
        echo "== gateway_d.out 全文关键行检索（启动期取证：MHD 版本对照/"
        echo "   HTTP start 失败 ERROR/shutdown 触发源——尾部 30 行被停机"
        echo "   日志占据时，此块是启动期唯一窗口）=="
        grep -nE "MHD|microhttpd|HTTP gateway|ERROR|FATAL|fatal|EBUSY|bind|shutting|start" "$AH/logs/gateway_d.out" 2>/dev/null | head -40 || true
        echo "== gateway_d.out 全文头部 25 行（启动最早阶段，含启动参数回显）=="
        head -n 25 "$AH/logs/gateway_d.out" 2>/dev/null || true
        echo "== 网络层取证（gateway 自称 started successfully"
        echo "   但 nc//dev/tcp 双探测法 120s 全败且 total_req=0——须定位矛盾层）=="
        echo "gateway.port 内容: [$(cat "$AH/run/gateway.port" 2>/dev/null | tr '\n' ' ')]"
        echo "nc 路径: $(command -v nc 2>/dev/null || echo 无)"
        command -v nc >/dev/null 2>&1 && nc -h 2>&1 | head -2 || true
        echo "-- LISTEN 套接字（netstat -an -p tcp，截 25 行）--"
        netstat -an -p tcp 2>/dev/null | grep -i listen | head -25 || true
        echo "-- LISTEN 套接字（lsof，截 25 行）--"
        lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | head -25 || true
        echo "-- 终局对照探测：8081(WS)/8082(H2) vs ${GWP}(HTTP) --"
        for _p in 8081 8082; do
            nc -z -w 1 127.0.0.1 "$_p" >/dev/null 2>&1 \
                && echo "nc $_p: 通" || echo "nc $_p: 不通"
        done
        echo "-- 终局诊断：nc -vz ${GWP}（完整 stderr）--"
        command -v nc >/dev/null 2>&1 \
            && nc -vz -w 2 127.0.0.1 "$GWP" 2>&1 | head -3 || true
        echo "-- 终局诊断：curl 独立探测手段 --"
        curl -sv --max-time 3 "http://127.0.0.1:${GWP}/" 2>&1 | head -8 || true
        echo "== 进程表（daemon 群/launcher/前端残留）=="
        ps aux 2>/dev/null | grep -E '[_]d( |$)|airymax|airy|[t]ui' | head -20 || true
        echo "== 前端路径诊断（launcher 前端选择三分支：TTY→Rust TUI/"
        echo "   非TTY→airy_cli -p 流式；LOGF verbose 必记录所选分支，"
        echo "   此块+停机时序即可定案死因）=="
        grep -nE "进入|前端|TUI|异常退出|续接|airy_cli|agentrt-tui" "$LOGF" 2>/dev/null \
            | cut -c 1-150 | tail -20 || true
        ls -la "$AH/bin/agentrt-tui" "$AH/bin/airy_cli" 2>/dev/null || true
        # ── 保尾区核心证据殿后：dump_file 只保尾部 9900B（9 段 × 1100B），
        # 置于 EV 头部的 launcher 日志会被整体挤丢（恰是定案证据）。
        # 行宽 cut 150 控总量（≈6.8KB），确保尾区完整保留。
        echo "== launcher 日志尾部 25 行（AIRYRT_TERM_LOG=verbose，核心取证）=="
        tail -n 25 "$LOGF" 2>/dev/null | cut -c 1-150 || true
        echo "== airymaxrt.log 尾部 20 行（boot 进度真身，含 debug）=="
        tail -n 20 "$AH/logs/airymaxrt.log" 2>/dev/null | cut -c 1-150 || true
        echo "== 死因判定（核心证据，务必保留）=="
        echo "gateway TCP 不可达: 127.0.0.1:${GWP}（探测 ${_i}s）"
        if [ -n "$_DEAD_AT" ]; then
            echo "launcher 早退: 第 ${_DEAD_AT} 次探测前已退出"
        else
            echo "launcher 早退: 未触发（满轮探测）"
        fi
        echo "launcher $L_STATE"
        echo "判读: 『进入流式 CLI』后 daemon 群秒停 → 前端进程非预期退出带动"
        echo "cleanup（CLI -p 分支）；『进入交互界面（Rust TUI）』→ TUI 非 TTY 死；"
        echo "rc=143/130 且 LOGF 有『收到信号』→外部信号退出；rc=1 且仅有『终局"
        echo "清理开始』→set -u/-e 内部直死（bash 3.2 空数组类）；rc=127→命令缺失"
        echo "launcher 黑匣子关键词: 『终局清理开始（exit_rc=N）』『收到 TERM/INT 信号』"
    } >"$EV" 2>&1 || true
    dump_file "phase4 取证" "$EV"
    _EXPECTED=1
    exit 1
fi
info "gateway online（127.0.0.1:${GWP}）"

# ─── 阶段 5：CLI 冒烟 ─────────────────────────────────────────────────────
info "CLI 冒烟: airy_cli -p /daemons"
# airy_cli -p 输出到 stdout；启动器自身亦写该日志，直接调用独立进程断言。
# macOS 无 timeout(1)：以后台 + 轮询实现 30s 超时（bash3.2 兼容）。
#
# 采样语义（rc5 实证修正）：旧实现「出现汇总行即锁定首次快照」，而汇总行在
# 任何状态都会打印——瞬时态（前端流式会话刚起、gateway 尚未对新连接就绪）
# 被当作终态。现改为「断言成立才收敛」：每轮取一次完整快照，最多 60 轮
# ×2s；判据本身一条不放宽（gateway online + 无 offline + N==M 且 M>0）。
OUT=""
_i=0
_ok=0
CLI_OUT="$AH/logs/clean-host-cli.out"
CLI_ERR="$AH/logs/clean-host-cli.err"
ATT="$AH/logs/clean-host-attempts.log"
# 末次非空快照：末轮 CLI 若输出为空（超时/秒退），CLI_OUT 会被覆写清空，
# 60 轮真实状态随之消失（rc11 实证：只剩 annotation 尾区的 daemon 日志）。
# 快照独立落盘，不被末轮空输出覆盖。
LAST_OUT="$AH/logs/clean-host-cli-last.out"
LAST_ERR="$AH/logs/clean-host-cli-last.err"
LAST_RC=""
LAST_ST=""
: >"$ATT"
: >"$LAST_OUT"
: >"$LAST_ERR"
printf '%s phase4-online-done\n' "$(date -u +%H:%M:%SZ)" >>"$ATT"
# probe_state <snapshot> → "gw=<online|offline|none> n=<N> m=<M> off=<n>"
probe_state() {
    local o="$1" gw sum n m off
    gw="$(printf '%s\n' "$o" | awk '$1 == "gateway" { print $2; exit }')"
    sum="$(printf '%s\n' "$o" | grep -E '^online [0-9]+/[0-9]+$' | tail -1)"
    n="${sum#online }"; n="${n%%/*}"
    m="${sum#*/}"
    off="$(printf '%s\n' "$o" | grep -c ' offline' || true)"
    printf 'gw=%s n=%s m=%s off=%s' "${gw:-none}" "${n:-?}" "${m:-?}" "${off:-0}"
}
smoke_ok() {
    local st="$1" n m
    case "$st" in
        "gw=online n="*" off=0") ;;
        *) return 1 ;;
    esac
    n="${st#*n=}"; n="${n%% *}"
    m="${st#*m=}"; m="${m%% *}"
    [ -n "$n" ] && [ -n "$m" ] && [ "$n" = "$m" ] && [ "$m" -gt 0 ]
}
# 冒烟失败取证（annotation 通道，job log 需 admin）。dump_file 只保尾部
# 9900B，故决定性证据（HTTP 直连计时/连接面/MHD 线程池行）置于尾部。
smoke_fail() {
    local EV="$AH/logs/clean-host-cli-evidence.txt"
    {
        echo "== 断言终态: attempts=${_i} ok=${_ok} =="
        echo "== launcher 日志尾部 12 行 =="
        tail -n 12 "$LOGF" 2>/dev/null | cut -c 1-150 || true
        echo "== gateway_d.out 尾部 40 行（[SIG] 触发行必须在窗口内）=="
        tail -n 40 "$AH/logs/gateway_d.out" 2>/dev/null | cut -c 1-150 || true
        echo "== 决定性证据：HTTP 直连计时（GET /health = CLI 判据同源）=="
        curl -sS --max-time 5 -o /dev/null \
            -w 'GET /health code=%{http_code} total=%{time_total}s\n' \
            "http://127.0.0.1:${GWP}/health" 2>&1 || true
        echo "GET /health body: $(curl -sS --max-time 5 "http://127.0.0.1:${GWP}/health" 2>&1 | head -c 200)"
        echo "== 决定性证据：POST / ping（launcher 健康探测同源）=="
        curl -sS --max-time 5 -o /dev/null \
            -w 'POST / code=%{http_code} total=%{time_total}s\n' \
            -X POST "http://127.0.0.1:${GWP}/" 2>&1 || true
        echo "== 决定性证据：gateway 连接面（LISTEN/ESTABLISHED）=="
        lsof -nP -iTCP:"${GWP}" 2>/dev/null | head -15 || true
        echo "ESTABLISHED 计数: $(lsof -nP -iTCP:"${GWP}" 2>/dev/null | grep -c ESTABLISHED || true)"
        echo "== 决定性证据：gateway MHD/线程池启动行 =="
        # 注意：日志每行前缀均含 [thread:，故关键字必须锚定到语义短语，
        # 否则 head -10 恒等于文件前 10 行（取证失真）。
        grep -nE "MHD_start_daemon|http_gateway_start|probe_listen|listening|thread pool" \
            "$AH/logs/gateway_d.out" 2>/dev/null | head -10 || true
        echo "== 决定性证据：gateway 停机触发源（SIG/自停/重启计数）=="
        grep -nE "\[SIG\]|stopped unexpectedly|Gateway service starting|HTTP gateway" \
            "$AH/logs/gateway_d.out" 2>/dev/null | tail -12 || true
        echo "== 决定性证据：supervisor 子进程死因（exit/signal/restart/backoff）=="
        grep -nE "gateway|exit|signal|restart|backoff|FAILED" \
            "$AH/logs/supervisor_d.out" 2>/dev/null | tail -20 || true
        echo "== 决定性证据：进程表（启动时刻/父子关系）=="
        ps -Ao pid,ppid,lstart,command 2>/dev/null \
            | grep -E '_d( |$)|airy_cli|airymaxrt' | grep -v grep | head -20 || true
        echo "== 决定性证据：gateway 重启次数 =="
        grep -c "Gateway service starting" "$AH/logs/gateway_d.out" 2>/dev/null || true
        # ── 尾区（dump_file 只保尾部 9900B）：CLI 侧断言失败的第一现场 =
        # 逐轮状态与末轮输出。置于尾部确保不被 daemon 日志挤出。
        echo "== 决定性证据：run/ 目录（套接字是否落地）=="
        ls -la "$AH/run" 2>/dev/null | head -24 || true
        echo "== 决定性证据：套接字直连 health_check（绕过 CLI 的独立通道）=="
        for _s in "$AH"/run/*.sock; do
            [ -S "$_s" ] || continue
            printf 'health_check %s -> ' "$(basename "$_s")"
            printf '{"jsonrpc":"2.0","id":1,"method":"health_check","params":{}}\n' \
                | nc -U -w 1 "$_s" 2>/dev/null | head -c 120 || true
            echo
        done
        echo "== 决定性证据：末次非空 CLI 快照 rc=${LAST_RC:-none} ${LAST_ST:-st=none} =="
        echo "== 逐轮快照摘要（尾部 15 轮）=="
        tail -n 15 "$ATT" 2>/dev/null || true
        echo "== 末轮 CLI stdout（末次非空，前 30 行）=="
        head -n 30 "$LAST_OUT" 2>/dev/null || true
        echo "== 末轮 CLI stderr（末次非空，前 10 行）=="
        head -n 10 "$LAST_ERR" 2>/dev/null || true
    } >"$EV" 2>&1 || true
    dump_file "CLI 冒烟取证" "$EV"
    fail "$*"
}
while [ "$_i" -lt 60 ]; do
    _i=$((_i + 1))
    _rc=0
    "$AH/bin/airy_cli" -p /daemons >"$CLI_OUT" 2>"$CLI_ERR" &
    _cpid=$!
    _t=0
    while [ "$_t" -lt 30 ] && kill -0 "$_cpid" 2>/dev/null; do
        sleep 1; _t=$((_t + 1))
    done
    if kill -0 "$_cpid" 2>/dev/null; then
        kill -KILL "$_cpid" 2>/dev/null || true
        wait "$_cpid" 2>/dev/null || true
        _rc=124
        : >"$CLI_OUT"
    else
        wait "$_cpid" 2>/dev/null || _rc=$?
    fi
    _o="$(cat "$CLI_OUT" 2>/dev/null || true)"
    _st="$(probe_state "$_o")"
    if [ -n "$_o" ]; then
        printf '%s\n' "$_o" >"$LAST_OUT"
        LAST_RC="$_rc"; LAST_ST="$_st"
    fi
    if [ -s "$CLI_ERR" ]; then
        cp -f "$CLI_ERR" "$LAST_ERR" 2>/dev/null || true
    fi
    _gwhttp="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 \
        "http://127.0.0.1:${GWP}/health" 2>/dev/null || true)"
    _gpids="$(pgrep -f 'gateway_d' 2>/dev/null | tr '\n' ',' || true)"
    printf '%s attempt=%s rc=%s %s gwhttp=%s gpids=%s\n' \
        "$(date -u +%H:%M:%SZ)" "$_i" "$_rc" "$_st" "${_gwhttp:-none}" \
        "${_gpids:-none}" >>"$ATT"
    if smoke_ok "$_st"; then
        OUT="$_o"; _ok=1; break
    fi
    sleep 2
done
if [ -n "$OUT" ]; then
    printf '%s\n' "$OUT" >"$CLI_OUT" 2>/dev/null || true
fi
printf '%s\n' "$OUT" | sed 's/^/    /' | head -30
summary_of() { printf '%s\n' "$OUT" | grep -E '^online [0-9]+/[0-9]+$' | tail -1; }
printf '%s\n' "$OUT" | grep -q "gateway online" || smoke_fail "冒烟断言失败: gateway 非 online（${_i} 轮采样）"
if printf '%s\n' "$OUT" | grep -q " offline"; then
    smoke_fail "冒烟断言失败: 存在 offline daemon（${_i} 轮采样）"
fi
SUMMARY="$(summary_of)"
[ -n "$SUMMARY" ] || smoke_fail "冒烟断言失败: 缺汇总行 online N/M（${_i} 轮采样）"
N="${SUMMARY#online }"; N="${N%%/*}"
M="${SUMMARY#*/}"
if [ "$N" != "$M" ] || [ "$M" -le 0 ]; then
    smoke_fail "冒烟断言失败: 汇总 ${SUMMARY}（要求 N==M 且 M>0）"
fi
info "CLI 冒烟通过: ${SUMMARY}（采样 ${_i} 轮）"

# ─── 阶段 6：安装树自证（status --json 与安装清单逐条目对账）──────────────
info "阶段 6 安装树自证: airymaxrt status --json"
STV="$(sed -n 's/^AIRY_VERSION=//p' "$AH/config/install.env" 2>/dev/null | head -1)"
[ -n "$STV" ] || fail "install.env 缺 AIRY_VERSION，无法核对安装树版本"
MF="$AH/install-manifest.json"
[ -f "$MF" ] || fail "安装清单缺失: $MF"
SJ="$AH/logs/clean-host-status.json"
SJE="$AH/logs/clean-host-status.err"
# 退出码不作判据：status 在组件缺失时按设计返回非 0；本节只核对安装树字节，
# 缺失项由下方逐项断言兜住。
bash "$AH/bin/airymaxrt-full" status --json >"$SJ" 2>"$SJE" || true
if ! grep -q '"bin_drift":0' "$SJ"; then
    dump_file "status --json" "$SJ"
    dump_file "status --json stderr" "$SJE"
    fail "bin_drift 非 0（安装树与清单不一致）"
fi
# 条数相等即无静默漏报：status 必须逐件覆盖 bin/。取件口径与 status_bins
# 完全一致（bin/* 且 [ -f ] 为真，含指向文件的符号链接；安装器落地的是
# 符号链接链，find -type f 会把它们全部漏掉）。
: >"$AH/logs/bin.lst"
for _f in "$AH"/bin/*; do
    [ -f "$_f" ] && printf '%s\n' "$_f" >>"$AH/logs/bin.lst"
done
grep -F '"path": "bin/' "$MF" >"$AH/logs/man-bin.lst" || true
CNT_DISK="$(wc -l <"$AH/logs/bin.lst" | tr -d ' ')"
CNT_ST="$(grep -o '{"name":' "$SJ" | wc -l | tr -d ' ')"
if [ "$CNT_DISK" != "$CNT_ST" ]; then
    dump_file "status --json" "$SJ"
    dump_file "安装清单 bin 条目" "$AH/logs/man-bin.lst"
    fail "status binaries=${CNT_ST} != 磁盘 ${CNT_DISK}（有件未被报告）"
fi
# 逐件：size/sha256 必须等于磁盘实测（防"报清单不报磁盘"）；清单登记件另须
# version=清单 tag 后缀且 drift=false。核验侧预置的 airymaxrt-full 不在清单内，
# 版本如实报 unknown——只校验其字节，不伪造登记；其余件未登记即判失败
# （清单漏登会让状态面永远无从自证，属本阶段要拦的静默腐坏）。
BAD=0
while IFS= read -r f; do
    bn="$(basename "$f")"
    sz="$(wc -c <"$f" 2>/dev/null | tr -d ' ')"
    sh="$(shasum -a 256 "$f" | awk '{print $1}')"
    if ! grep -qF "{\"name\":\"${bn}\",\"size\":${sz},\"sha256\":\"${sh}\"" "$SJ"; then
        BAD=$((BAD + 1))
        echo "  !! ${bn} size/sha256 与 status 不符" >&2
        continue
    fi
    ln="$(awk -v p="\"path\": \"bin/${bn}\"" 'index($0, p) { print; exit }' "$MF")"
    tg="unknown"
    if [ -n "$ln" ]; then
        tg="${ln#*\"tag\": \"}"; tg="${tg%%\"*}"; tg="${tg#tag:}"
        [ -n "$tg" ] || tg=unknown
    elif [ "$bn" != "airymaxrt-full" ]; then
        BAD=$((BAD + 1))
        echo "  !! ${bn} 未登记在安装清单（状态面无版本可核）" >&2
    fi
    if ! grep -qF "{\"name\":\"${bn}\",\"size\":${sz},\"sha256\":\"${sh}\",\"version\":\"${tg}\",\"drift\":false}" "$SJ"; then
        BAD=$((BAD + 1))
        echo "  !! ${bn} 版本/drift 与清单不符（期望 ${tg}）" >&2
    fi
done <"$AH/logs/bin.lst"
if [ "$BAD" -ne 0 ]; then
    dump_file "status --json" "$SJ"
    dump_file "安装清单 bin 条目" "$AH/logs/man-bin.lst"
    fail "安装树自证失败: ${BAD} 个二进制与 status/清单不符"
fi
info "安装树自证通过: ${CNT_DISK} 个二进制 size/sha256 一致、清单登记件版本齐（${STV}，drift=0）"

# ─── 阶段 7：收尾 ─────────────────────────────────────────────────────────
kill -TERM "$L_PID" 2>/dev/null || true
sleep 3
kill -KILL "$L_PID" 2>/dev/null || true
exec 9>&- 2>/dev/null || true
rm -f "$CTRL"
echo "[OK] macOS 干净真机核验通过: $SUMMARY | gateway 127.0.0.1:${GWP}"
