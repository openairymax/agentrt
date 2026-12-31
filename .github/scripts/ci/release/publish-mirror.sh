#!/usr/bin/env bash
# ============================================================================
# AgentRT 发布镜像：把 atomgit Release（SSoT）同一附件集镜像到
# GitHub Releases 与 Gitee Releases
#
# 背景（0.1.13 M13，用户实证反馈）：publish-release.sh 仅向 atomgit 上传
# 附件，GitHub/Gitee 长期"只有 tag 没有 Releases（空，无二进制包）"。
# 本脚本在 atomgit 发布成功后，把同一 dist 附件集（平台包 tar.gz/zip +
# sha256 + cosign sig + manifest.<channel>.json + GPG asc + install.sh/ps1）
# 镜像到两平台，附件字节与 atomgit 完全同源（不再经 atomgit 慢通道回拉大件）。
#
# 幂等（同版本重跑安全，对齐 C4 覆盖语义）：
#   - 远端内容与本地一致 → 跳过（不重复上传、不产生重复附件）；
#   - 远端内容不一致 → 按附件 id 删除后重传（GH/Gitee 同语义）；
#   - Release 元数据（标题/正文/prerelease）每次强制对齐。
#   判据是"内容一致"而非"大小一致"，理由与分级见 remote_identical()。
#
# 用法：
#   ./publish-mirror.sh v0.1.13-rc9 [DIST_DIR]
# 环境变量：
#   GH_TOKEN            GitHub 令牌（需 contents:write；CI 用 GITHUB_TOKEN）
#   GITEE_TOKEN         Gitee 访问令牌（复用 sync-mirror 的 GT_TOKEN）
#   GITHUB_REPO         默认 openairymax/agentrt
#   GITEE_REPO          默认 openairymax/agentrt
#   SKIP_GITEE=1        只镜像 GitHub（快通道先行），Gitee 段交由
#                       mirror-release.yml 后台幂等补齐（U-3 方案 A）
#   SKIP_PRUNE=1        跳过镜像面版本保留（分片并行镜像时仅主片执行收敛）
#   FETCH_MISSING=1     dist 缺件时从 atomgit release 下载补齐（历史版本
#                       回填模式：release-dist 工件天然缺 manifest/sig 小件）
#   RELEASE_NOTES       发布说明正文（显式优先；三端正文纠偏用）
#   RELEASE_NOTES_FILE  发布说明文件（release.yml 传 dist/notes.txt）
#                       正文来源全缺时：既有 Release 正文保持不动，仅创建
#                       新 Release 退回落款行（历史回填不得清空社区说明）
#   MIRROR_VERIFY_MAX_BYTES  内容级校验体积上限（默认 1MiB）：远端无摘要
#                       时，不超过该体积的附件会取回远端字节做 sha256 比对
#   AIRY_PRUNE_ONLY=1   仅执行镜像面版本保留（窗口收敛）后退出（运维后门，
#                       不读取本地 dist，无需 DIST_DIR）
#   AIRY_KEEP_VERSIONS=N 每通道保留版本数（默认 3：当前+上两个，同 SSoT 面）
#   DRY_RUN=1           模拟（零网络：仅打印将执行的动作）
# 退出：fail-closed——任一平台任一附件失败即非零退出。
# ============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;36m'; NC='\033[0m'
log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_fail() { echo -e "${RED}[FAIL]${NC} $*" >&2; }

VERSION="${1:-}"
DIST_DIR="${2:-}"
DRY_RUN="${DRY_RUN:-0}"
# 布尔开关归一：调用方可能传 shell 惯用值（1/true）或 CI 的 JSON 布尔
# 字面量（true/false）。只在此处判定，下游一律按 0/1 比较。
case "${FETCH_MISSING:-}" in
    1|true|TRUE|yes|on) FETCH_MISSING=1 ;;
    *)                  FETCH_MISSING=0 ;;
esac
GITHUB_REPO="${GITHUB_REPO:-openairymax/agentrt}"
GITEE_REPO="${GITEE_REPO:-openairymax/agentrt}"
ATOMGIT_REPO="${ATOMGIT_REPO:-openairymax/agentrt}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 停滞中断（注入所有数据面 curl）：默认 curl 无读超时，对端 socket 假死即
# 无界等待——0.1.15 实证一次镜像 run 的上传步挂住 76min+，并因并发组把后续
# 纠偏 run 一并堵死。语义取"停滞"而非"限时"：连续 60s 平均速率 <1KB/s 才
# 放弃，大件正常传输不受影响。
CURL_STALL=(--speed-limit 1024 --speed-time 60)

# 内容级校验体积上限（字节）。文本侧车（.sha256/.sig/.asc/manifest.*.json/
# install 脚本）远小于此值，平台包远大于此值。
MIRROR_VERIFY_MAX_BYTES="${MIRROR_VERIFY_MAX_BYTES:-1048576}"

# 凭据脱敏（对齐 publish-release.sh redact 语义）：Gitee access_token 走
# query/form，curl 失败时会把完整 URL 回显到 stderr，必须过滤。
redact() { sed -E 's#(https?://)[^/?]*[^?]*\?*#https://***#' /dev/null; \
           sed -E 's#access_token=[^&" ]*#access_token=***#g'; }

# 本脚本目录（共享超窗判定脚本 airy_release_prune.py 所在；与 SSoT 面
# publish-release.sh 的判窗实现严格同源，禁止内联副本）。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ─── 平台 API 基元（镜像主链与版本保留共用，定义上移避免重复）──────────────
gh_api() {
    curl -fsS --connect-timeout 20 "${CURL_STALL[@]}" \
        -H "Authorization: Bearer ${GH_TOKEN}" \
        -H "Accept: application/vnd.github+json" "$@" 2>&1
}

# 取回 GitHub 附件原始字节（内容级校验用）。匿名 download_url 会撞 WAF，
# 必须走 API + application/octet-stream（0.1.15 实证匿名 403）。
gh_asset_bytes() {
    curl -fsS --connect-timeout 20 "${CURL_STALL[@]}" \
        -H "Authorization: Bearer ${GH_TOKEN}" \
        -H "Accept: application/octet-stream" \
        "https://api.github.com/repos/${GITHUB_REPO}/releases/assets/$1"
}

gitee_api() {
    local out rc
    out="$(curl -fsS --connect-timeout 20 "${CURL_STALL[@]}" "$@" 2> >(redact >&2))"; rc=$?
    [ $rc -eq 0 ] && printf '%s' "$out"
    return $rc
}

# 瞬时传输故障判定：仅这些 curl 退出码值得重试（解析/连接/超时/断流/TLS/
# 5xx）。4xx 语义错误（如重名 400）重试无益，交由调用方按失败记录。
gitee_transient() {
    case "$1" in 5|6|7|18|28|35|52|55|56) return 0 ;; esac
    return 1
}

# 退避重试包装：仅在 gitee_transient 命中时重试三次（5s/10s），其余错误
# 立即返回，避免把语义失败拖成超时。Gitee 对 GitHub runner 出口存在间歇
# 超时（0.1.21 镜像重跑实证：清单取样与删除各 20s 超时），单次即放弃会把
# 网络抖动记成附件失败。
retry_transient() {
    local try=1 rc
    while :; do
        rc=0
        "$@" || rc=$?
        [ "$rc" -eq 0 ] && return 0
        if [ "$try" -ge 3 ] || ! gitee_transient "$rc"; then
            return "$rc"
        fi
        # 告警必须走 stderr：本包装的 stdout 是调用方拿到的数据（JSON/字节），
        # 混入提示会破坏解析。
        log_warn "Gitee 瞬时失败（rc=${rc}），第 ${try} 次退避后重试" >&2
        sleep $((try * 5))
        try=$((try + 1))
    done
}

gitee_call() {
    retry_transient gitee_api "$@"
}

# Gitee tag 前置探测（三态）：0 存在 / 1 列表有效但缺该 tag / 2 不可达。
# curl 超时或返回非列表时，旧实现把空响应交给 json.load，异常与「缺 tag」
# 落同一分支——0.1.21 镜像重跑实证：探测 20s 超时被误报为 tag 未同步。
# 网络失败按退避重试，仍不可达则单独标记，绝不据此判定 tag 缺失。
gitee_tag_state() {
    local i body rc prc
    for i in 1 2 3; do
        rc=0
        body="$(gitee_api -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/tags" \
            --data-urlencode "access_token=${GITEE_TOKEN}" \
            --data-urlencode "per_page=100" 2>/dev/null)" || rc=$?
        if [ "$rc" -eq 0 ]; then
            if python3 -c 'import json,sys
try:
    d=json.loads(sys.argv[1])
except Exception:
    sys.exit(2)
if not isinstance(d,list):
    sys.exit(2)
sys.exit(0 if any(isinstance(t,dict) and t.get("name")==sys.argv[2] for t in d) else 1)' \
                "$body" "$VERSION"; then
                return 0
            else
                prc=$?
                [ "$prc" -eq 1 ] && return 1
            fi
        fi
        sleep $((i * 5))
    done
    return 2
}

# 取回 Gitee 附件原始字节（内容级校验用）。Gitee attach_files 无摘要端点，
# 只能按 release 下载路径取样比对。
# 必须跟随重定向：Gitee 下载路径实测为 302 → attach_files/…/download 302
# → 对象存储 200 的三跳链，缺 -L 时 curl 把中间的 HTML 重定向存根当正文
# （0.1.21 实证：侧车件 102B 存根 144~175B），内容比对恒判不符，每轮镜像
# 都误重传全部小件，并因多分片并发删除同 id 产生 404 噪声。
gitee_asset_bytes() {
    retry_transient curl -fsSL --connect-timeout 20 --max-redirs 5 "${CURL_STALL[@]}" \
        "https://gitee.com/${GITEE_REPO}/releases/download/${VERSION}/$1"
}

[ -n "$VERSION" ] || { echo "用法: $0 <版本号> [DIST_DIR]"; exit 1; }
# AIRY_PRUNE_ONLY=1 为运维后门（仅收敛镜像面版本窗口，不读取本地 dist），
# 不要求 DIST_DIR（对齐 publish-release.sh 后门语义）；其余模式必须存在。
if [ "${AIRY_PRUNE_ONLY:-0}" != "1" ]; then
    [ -n "$DIST_DIR" ] && [ -d "$DIST_DIR" ] || { log_fail "DIST_DIR 不存在: ${DIST_DIR:-<空>}"; exit 1; }
fi

# ─── 阶段 0：镜像面版本保留（社区窗口：每通道仅留最新 N 版）────────────────
# 策略与 SSoT 面（publish-release.sh airy_prune_old）同源：只保留当前版本
# + 上两个，按通道分窗（stable/rc/beta 各留 AIRY_KEEP_VERSIONS，默认 3），
# 绝不全局统一窗口——rc 迭代密集会挤占 stable 窗口，破坏在装用户自更新链。
# 超窗判定共用 airy_release_prune.py（判定实现只此一份）。镜像面职责只在
# 远端：判窗基准 = 镜像平台远端现存 Release 全集（本地 dist 台面整理由
# SSoT 面负责）；列举失败视为空 → 不判删，保守不误删（fail-soft）。
gh_list_rel_tags() {
    # GitHub Release 列举：输出 "tag_name id" 对（每行）。跳过 draft——
    # 可能是并发进行中的发布，且 draft 不占社区下载面。分页 per_page=100。
    local page=1 batch n
    while :; do
        batch="$(gh_api "https://api.github.com/repos/${GITHUB_REPO}/releases?per_page=100&page=${page}" \
            | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
for r in d:
    if isinstance(r,dict) and not r.get("draft"):
        print(r.get("tag_name",""), r.get("id",""))' || true)"
        batch="$(printf '%s\n' "$batch" | sed '/^$/d')"
        [ -n "$batch" ] || break
        printf '%s\n' "$batch"
        n="$(printf '%s\n' "$batch" | wc -l)"
        [ "$n" -lt 100 ] && break
        page=$((page + 1))
    done
}

gitee_list_rel_tags() {
    # Gitee Release 列举：输出 "tag_name id" 对。Gitee 无 draft 概念；
    # 显式 per_page=100（v5 默认页长 20，rc10 实证教训）。
    local page=1 batch n
    while :; do
        batch="$(gitee_api -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases" \
            --data-urlencode "access_token=${GITEE_TOKEN}" \
            --data-urlencode "per_page=100" \
            --data-urlencode "page=${page}" \
            | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
for r in d:
    if isinstance(r,dict):
        print(r.get("tag_name",""), r.get("id",""))' || true)"
        batch="$(printf '%s\n' "$batch" | sed '/^$/d')"
        [ -n "$batch" ] || break
        printf '%s\n' "$batch"
        n="$(printf '%s\n' "$batch" | wc -l)"
        [ "$n" -lt 100 ] && break
        page=$((page + 1))
    done
}

# 镜像面超窗删除（DELETE release 对象，tag 本体保留——三平台口径一致）。
# 删除 fail-soft：失败仅告警不进 failed.txt，不阻断镜像主链；旧版本多留
# 一期无害，下期发布/PRUNE_ONLY 重跑自动收敛。远端全集为空（列举失败）
# 时判定自然为空，不误删。
mirror_prune_face() {
    local keep="${AIRY_KEEP_VERSIONS:-3}"
    log_info "镜像面版本保留处理（每通道保留 ${keep} 版，当前 ${VERSION} 永保留）…"
    local tags over t rid
    if [ -n "${GH_TOKEN:-}" ]; then
        tags="$(gh_list_rel_tags || true)"
        over="$(printf '%s\n' "$tags" | awk '{print $1}' \
            | python3 "${SCRIPT_DIR}/airy_release_prune.py" "$keep" "$VERSION" || true)"
        if [ -n "$over" ]; then
            log_info "GitHub 超窗版本:"
            sed 's/^/  - /' <<<"$over"
            while IFS= read -r t; do
                [ -n "$t" ] || continue
                rid="$(awk -v t="$t" '$1==t{print $2; exit}' <<<"$tags")"
                [ -n "$rid" ] || { log_warn "GitHub 超窗版本无 release id，跳过: ${t}"; continue; }
                if [ "$DRY_RUN" = "1" ]; then
                    log_info "DRY-RUN: DELETE GitHub release ${t} (id=${rid})"
                elif gh_api -X DELETE "https://api.github.com/repos/${GITHUB_REPO}/releases/${rid}" >/dev/null; then
                    log_ok "GitHub 超窗 Release 已删除: ${t}"
                else
                    log_warn "GitHub 超窗 Release 删除失败（fail-soft，下期重试收敛）: ${t}"
                fi
            done <<<"$over"
        else
            log_ok "GitHub 版本窗口合规（每通道 ${keep} 版）"
        fi
    else
        log_warn "缺 GH_TOKEN，跳过 GitHub 镜像面版本保留"
    fi
    if [ -n "${GITEE_TOKEN:-}" ]; then
        tags="$(gitee_list_rel_tags || true)"
        over="$(printf '%s\n' "$tags" | awk '{print $1}' \
            | python3 "${SCRIPT_DIR}/airy_release_prune.py" "$keep" "$VERSION" || true)"
        if [ -n "$over" ]; then
            log_info "Gitee 超窗版本:"
            sed 's/^/  - /' <<<"$over"
            while IFS= read -r t; do
                [ -n "$t" ] || continue
                rid="$(awk -v t="$t" '$1==t{print $2; exit}' <<<"$tags")"
                [ -n "$rid" ] || { log_warn "Gitee 超窗版本无 release id，跳过: ${t}"; continue; }
                if [ "$DRY_RUN" = "1" ]; then
                    log_info "DRY-RUN: DELETE Gitee release ${t} (id=${rid})"
                elif gitee_api -X DELETE \
                    "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${rid}?access_token=${GITEE_TOKEN}" >/dev/null; then
                    log_ok "Gitee 超窗 Release 已删除: ${t}"
                else
                    log_warn "Gitee 超窗 Release 删除失败（fail-soft，下期重试收敛）: ${t}"
                fi
            done <<<"$over"
        else
            log_ok "Gitee 版本窗口合规（每通道 ${keep} 版）"
        fi
    else
        log_warn "缺 GITEE_TOKEN，跳过 Gitee 镜像面版本保留"
    fi
}

# 后门入口：无需走镜像主链，独立对两平台远端现状执行窗口收敛。
if [ "${AIRY_PRUNE_ONLY:-0}" = "1" ]; then
    [ -n "${GH_TOKEN:-}" ] || [ -n "${GITEE_TOKEN:-}" ] \
        || { log_fail "AIRY_PRUNE_ONLY=1 需 GH_TOKEN 或 GITEE_TOKEN 至少其一"; exit 1; }
    log_info "仅执行镜像面版本保留: ${VERSION}"
    mirror_prune_face
    exit 0
fi

# ─── 通道判定（与 publish-release.sh 同源）─────────────────────────────────
case "$VERSION" in
    *-rc*)     CHANNEL="rc";     PRERELEASE="true" ;;
    *-beta*)   CHANNEL="beta";   PRERELEASE="true" ;;
    *)         CHANNEL="stable"; PRERELEASE="false" ;;
esac
log_info "AgentRT 发布镜像 ${VERSION}（通道: ${CHANNEL}）"
log_info "制品目录: ${DIST_DIR}  目标: ${GITHUB_REPO} (GitHub) + ${GITEE_REPO} (Gitee)"

# ─── 收集附件（与 publish-release.sh 上传清单完全同口径）───────────────────
# 回填引导：历史版本在 CI 侧没有 release-dist 工件，dist 天然为空。此时若
# 直接判空退出，FETCH_MISSING 永远不可达（v0.1.18 实证）。故先以 atomgit
# （SSoT）Release 的附件名为准枚举平台包，再交给下方回填循环下载。
mirror_bootstrap() {
    [ "$FETCH_MISSING" = "1" ] || return 1
    mkdir -p "$DIST_DIR"
    local api name code resp
    api="https://api.atomgit.com/api/v5/repos/${ATOMGIT_REPO}/releases/tags/${VERSION}"
    # 空令牌等价匿名（实测 200），故单次请求按令牌是否就位取值，不分支。
    resp="$(curl -sS --connect-timeout 20 "${CURL_STALL[@]}" \
        -H "PRIVATE-TOKEN: ${ATOMGIT_TOKEN:-}" -w '\n%{http_code}' "$api" 2>/dev/null || true)"
    code="${resp##*$'\n'}"
    resp="${resp%$'\n'*}"
    if [ "$code" != "200" ]; then
        log_warn "atomgit Release 查询失败（HTTP ${code:-000}）：${api}"
        return 1
    fi
    local -a names=()
    while IFS= read -r name; do
        case "$name" in
            agentrt-"$VERSION"-*.tar.gz|agentrt-"$VERSION"-*.zip)
                names+=("$DIST_DIR/$name") ;;
        esac
    done < <(printf '%s' "$resp" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
for a in d.get("assets") or []: print(a.get("name") or "")' 2>/dev/null || true)
    if [ "${#names[@]}" -eq 0 ]; then
        log_warn "atomgit Release 无平台包可回填：${api}（响应 ${#resp} 字节）"
        return 1
    fi
    ARTIFACTS=("${names[@]}")
    log_info "dist 无平台包，回填引导自 atomgit：${#ARTIFACTS[@]} 个"
}

ARTIFACTS=()
for f in "$DIST_DIR"/agentrt-${VERSION}-*.tar.gz "$DIST_DIR"/agentrt-${VERSION}-*.zip; do
    [ -e "$f" ] || continue
    ARTIFACTS+=("$f")
done
if [ "${#ARTIFACTS[@]}" -eq 0 ]; then
    mirror_bootstrap \
        || { log_fail "dist 无平台包（agentrt-${VERSION}-*）且 atomgit 无可回填附件"; exit 1; }
fi

MANIFEST="$DIST_DIR/manifest.${CHANNEL}.json"
declare -a ASSETS=()
for f in "${ARTIFACTS[@]}" "${ARTIFACTS[@]/%/.sha256}" "${ARTIFACTS[@]/%/.sig}" \
         "$MANIFEST" "$MANIFEST.asc" "$DIST_DIR/install.sh" "$DIST_DIR/install.ps1"; do
    if [ -e "$f" ]; then
        ASSETS+=("$f")
    elif [ "$FETCH_MISSING" = "1" ]; then
        # 回填模式：从 atomgit release 下载缺件（历史版本回填典型场景：
        # release-dist 工件缺 manifest/asc/sig 等发布期生成的小件）
        url="https://atomgit.com/${ATOMGIT_REPO}/releases/download/${VERSION}/$(basename "$f")"
        log_warn "dist 缺件，回填: $(basename "$f") <- atomgit"
        if [ "$DRY_RUN" = "1" ]; then
            log_info "DRY-RUN: curl -fsSL -o '$f' '$url'"
            ASSETS+=("$f")   # DRY-RUN 假定回填成功，走通后续打印
        elif curl -fsSL --connect-timeout 20 --retry 3 "${CURL_STALL[@]}" -o "$f" "$url"; then
            ASSETS+=("$f")
        else
            log_fail "回填失败: $(basename "$f")（atomgit release 无此附件？）"
            echo "fetch:$(basename "$f")" >> "$TMP/failed.txt"
        fi
    else
        log_fail "dist 缺件: $(basename "$f")（FETCH_MISSING=1 可从 atomgit 回填）"
        echo "missing:$(basename "$f")" >> "$TMP/failed.txt"
    fi
done

# 发布说明正文（BODY 为 JSON 字符串字面量；**空表示无来源**——此时对已存在
# 的 Release 一律不覆盖正文，见下方各 PATCH 分支）。历史回填实证：dist 无
# notes.txt 时若用一行占位串落库，会把已发布的社区说明清空，故占位串只允许
# 用于"创建新 Release"（创建必须有正文）。来源优先级：
#   1) 显式 RELEASE_NOTES（调用方就地覆盖，如三端正文纠偏）
#   2) RELEASE_NOTES_FILE（release.yml 传 notes.txt）
#   3) dist/notes.txt（release job 生成）
#   4) atomgit（SSoT）Release 既有正文——历史回填与 SSoT 同源，天然三端一致
# 前三者面均向社区公开场合，不得出现内部工程流水。
BODY=""
if [ -n "${RELEASE_NOTES:-}" ]; then
    BODY="$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$RELEASE_NOTES")"
elif [ -n "${RELEASE_NOTES_FILE:-}" ] && [ -f "$RELEASE_NOTES_FILE" ]; then
    BODY="$(python3 -c 'import json,sys;print(json.dumps(open(sys.argv[1],encoding="utf-8").read()))' "$RELEASE_NOTES_FILE")"
elif [ -f "$DIST_DIR/notes.txt" ]; then
    BODY="$(python3 -c 'import json,sys;print(json.dumps(open(sys.argv[1],encoding="utf-8").read()))' "$DIST_DIR/notes.txt")"
else
    _ssot="$(curl -fsS --connect-timeout 20 "${CURL_STALL[@]}" \
        "https://api.atomgit.com/api/v5/repos/${ATOMGIT_REPO}/releases/tags/${VERSION}" 2>/dev/null \
        | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
print(json.dumps(d.get("body") or ""))' 2>/dev/null || true)"
    if [ -n "$_ssot" ] && [ "$_ssot" != '""' ]; then
        BODY="$_ssot"
        log_info "正文取自 atomgit（SSoT）既有 Release"
    fi
fi
[ -n "$BODY" ] || log_warn "无正文来源（notes/notes.txt/atomgit 均缺）：既有 Release 正文保持不动"

# 创建新 Release 用的正文：无来源时退回一行兜底（创建必须有正文；
# 对齐既有 Release 时 BODY 空则整体不覆盖）。
BODY_CREATE="$(python3 -c 'import json,sys
b=json.loads(sys.argv[1])
print(json.dumps(b or ("AgentRT %s\n\nhttps://atomgit.com/%s/releases/tag/%s" % (sys.argv[2], sys.argv[3], sys.argv[2]))))' \
    "${BODY:-null}" "$VERSION" "$ATOMGIT_REPO")"

if [ "${#ASSETS[@]}" -eq 0 ]; then
    log_fail "无可镜像附件"; exit 1
fi
log_info "待镜像附件 ${#ASSETS[@]} 个"

# ─── 幂等判据：内容一致（而非大小一致）──────────────────────────────────────
# 附件字节大小相同 ≠ 内容相同：.sha256/.sig/.asc 等文本侧车长度恒定，重新
# 构建后内容已变而大小不变——只比大小会永久跳过陈旧侧车，而平台包因大小
# 变化被删除重传，于是"本体已刷新、侧车停留上一轮"，端内自相矛盾。
# 0.1.15 实证：GitHub v0.1.15 有 17 项侧车与本体哈希不符（atomgit SSoT 正确）。
# 判据分级（自上而下取第一个可用的）：
#   1) 远端给出 sha256 摘要（GitHub assets.digest）→ 精确比对，零额外网络；
#   2) 远端无摘要，且本地体积 ≤ MIRROR_VERIFY_MAX_BYTES → 取回远端字节比对；
#   3) 远端无摘要且为大件 → 退化到大小比对（回拉全量二进制的成本高于收益；
#      Gitee 无摘要端点，平台包只能止步于此）。
# 返回 0 = 远端内容与本地一致（可跳过）；非 0 = 需要重传。
# 用法：remote_identical <本地文件> <远端大小> <远端摘要或空> [取字节命令 参数…]
remote_identical() {
    local f="$1" esz="$2" edig="${3:-}" lsha rsha t
    lsha="$(sha256sum "$f" | awk '{print $1}')"
    if [ -n "$edig" ]; then
        [ "${edig#sha256:}" = "$lsha" ] && return 0
        log_warn "远端摘要与本地不符（重传收敛）: $(basename "$f")"
        return 1
    fi
    if [ -n "$esz" ] && [ "$esz" != "$(stat -c%s "$f")" ]; then return 1; fi
    if [ "$#" -le 3 ] || [ "$(stat -c%s "$f")" -gt "$MIRROR_VERIFY_MAX_BYTES" ]; then
        return 0   # 无摘要且无从取样：仅大小可判，且大小已一致
    fi
    t="$(mktemp)"
    if "$4" "${@:5}" >"$t" 2>/dev/null; then
        rsha="$(sha256sum "$t" | awk '{print $1}')"; rm -f "$t"
        [ "$rsha" = "$lsha" ] && return 0
        log_warn "远端内容与本地不符（重传收敛）: $(basename "$f")"
        return 1
    fi
    rm -f "$t"
    log_warn "远端内容取样失败，按不一致处理（重传收敛）: $(basename "$f")"
    return 1
}

# ─── 阶段 1：GitHub Releases ───────────────────────────────────────────────
if [ "${GH_TOKEN:-}" ] && [ "$DRY_RUN" != "1" ]; then
    # 前置：tag 必须已在 GH（sync-mirror 同步）。GH create release 对不存在
    # 的 tag 会静默在默认分支头建 tag——那是错误对象，必须 fail-closed。
    if ! gh_api "https://api.github.com/repos/${GITHUB_REPO}/git/ref/tags/${VERSION}" >/dev/null; then
        log_fail "GitHub 缺 tag ${VERSION}（先由 sync-mirror 同步，再镜像）"
        echo "gh:tag-missing" >> "$TMP/failed.txt"
    else
        rel_json="$(gh_api "https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${VERSION}" || true)"
        REL_ID=""
        if [ -n "$rel_json" ]; then
            REL_ID="$(python3 -c 'import json,sys;print(json.load(sys.stdin).get("id",""))' <<<"$rel_json" 2>/dev/null || true)"
        fi
        if [ -n "$REL_ID" ]; then
            log_info "GitHub release 已存在 (id=${REL_ID})，对齐元数据…"
        else
            log_info "创建 GitHub release ${VERSION}…"
            create_json="$(python3 -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"name":sys.argv[1],"body":json.loads(sys.argv[2]),"prerelease":sys.argv[3]=="true"}))' "$VERSION" "$BODY_CREATE" "$PRERELEASE")"
            rel_json="$(gh_api -X POST -H "Content-Type: application/json" \
                -d "$create_json" "https://api.github.com/repos/${GITHUB_REPO}/releases" || true)"
            REL_ID=""
            [ -n "$rel_json" ] && REL_ID="$(python3 -c 'import json,sys;print(json.load(sys.stdin).get("id",""))' <<<"$rel_json" 2>/dev/null || true)"
            if [ -n "$REL_ID" ]; then log_ok "GitHub release 已创建 (id=${REL_ID})"; else
                log_fail "GitHub release 创建失败"; echo "gh:create" >> "$TMP/failed.txt"; fi
        fi
        if [ -n "${REL_ID:-}" ]; then
            # 元数据强制对齐（幂等）
            patch_json="$(python3 -c 'import json,sys
d={"name":sys.argv[1],"prerelease":sys.argv[3]=="true"}
if sys.argv[2]: d["body"]=json.loads(sys.argv[2])
print(json.dumps(d))' "$VERSION" "$BODY" "$PRERELEASE")"
            gh_api -X PATCH -H "Content-Type: application/json" -d "$patch_json" \
                "https://api.github.com/repos/${GITHUB_REPO}/releases/${REL_ID}" >/dev/null \
                || { log_fail "GitHub release 元数据对齐失败"; echo "gh:patch" >> "$TMP/failed.txt"; }
            # 现有附件清单：name size id digest。digest 为服务端计算的
            # "sha256:<hex>"，是零成本的内容级判据（无 digest 的旧附件以
            # "-" 占位）。注意 f-string 表达式内不得用 \" 转义（Python<3.12
            # 语法错误，rc9 实证清单恒空→重传撞 422）。
            gh_api "https://api.github.com/repos/${GITHUB_REPO}/releases/${REL_ID}/assets?per_page=100" \
                | python3 -c 'import json,sys
for a in json.load(sys.stdin): print(a["name"], a["size"], a["id"], a.get("digest") or "-")' > "$TMP/gh-assets.txt" \
                || { : > "$TMP/gh-assets.txt"; log_warn "GitHub 附件清单获取失败，按全量新传处理"; }
            for f in "${ASSETS[@]}"; do
                b="$(basename "$f")"; sz="$(stat -c%s "$f")"
                line="$(grep -F "$b " "$TMP/gh-assets.txt" | head -1 || true)"
                if [ -n "$line" ]; then
                    esz="$(awk '{print $2}' <<<"$line")"; aid="$(awk '{print $3}' <<<"$line")"
                    edig="$(awk '{print $4}' <<<"$line")"; [ "$edig" = "-" ] && edig=""
                    if remote_identical "$f" "$esz" "$edig" gh_asset_bytes "$aid"; then
                        log_ok "GitHub 内容一致（跳过）: ${b}"; continue
                    fi
                    log_warn "GitHub 附件需刷新，删除重传: ${b}"
                    gh_api -X DELETE "https://api.github.com/repos/${GITHUB_REPO}/releases/assets/${aid}" >/dev/null \
                        || { log_fail "GitHub 旧附件删除失败: ${b}"; echo "gh:${b}" >> "$TMP/failed.txt"; continue; }
                fi
                log_info "GitHub 上传: ${b} (${sz}B)"
                if gh_api -X POST -H "Content-Type: application/octet-stream" --data-binary @"$f" \
                    "https://uploads.github.com/repos/${GITHUB_REPO}/releases/${REL_ID}/assets?name=${b}" \
                    >"$TMP/up.out"; then
                    log_ok "GitHub 上传完成: ${b}"
                elif grep -q 'already_exists' "$TMP/up.out" 2>/dev/null; then
                    # 422 already_exists=服务端同名确认（dedup 清单竞态兜底）：
                    # 内容同源（atomgit SSOT 同一 dist），按幂等成功处理，
                    # 不再误报 fail（rc9 实证 18 资产被误报）。
                    log_ok "GitHub 已有（服务端确认，幂等跳过）: ${b}"
                else
                    log_fail "GitHub 上传失败: ${b}（错误体尾部如下）"
                    tail -c 400 "$TMP/up.out" | sed 's/^/    up: /'
                    echo "gh:${b}" >> "$TMP/failed.txt"
                fi
            done
        fi
    fi
else
    [ "$DRY_RUN" = "1" ] && log_info "DRY-RUN: 跳过 GitHub 镜像（${#ASSETS[@]} 个附件）" \
        || { log_fail "缺 GH_TOKEN"; echo "gh:no-token" >> "$TMP/failed.txt"; }
fi

# ─── 阶段 2：Gitee Releases ────────────────────────────────────────────────
if [ "${GITEE_TOKEN:-}" ] && [ "${SKIP_GITEE:-0}" != "1" ] && [ "$DRY_RUN" != "1" ]; then
    # 前置：tag 必须已在 Gitee（sync-mirror 同步）；否则 release 会绑错对象。
    # 端点用列表 GET /tags（Gitee v5 无单 tag 详情端点 /tags/{tag}——即使
    # tag 存在也回 HTML 404 页而非 JSON，rc9 双向实证；/repository/tags 同
    # 样不存在恒 404）。per_page=100 单页覆盖；tag 名精确匹配防前缀误配。
    # 探测三态见 gitee_tag_state：不可达不得判成缺失。
    _tag_rc=0
    gitee_tag_state || _tag_rc=$?
    if [ "$_tag_rc" -eq 1 ]; then
        log_fail "Gitee 缺 tag ${VERSION}（先由 sync-mirror 同步，再镜像）"
        echo "gitee:tag-missing" >> "$TMP/failed.txt"
    elif [ "$_tag_rc" -ne 0 ]; then
        log_fail "Gitee tag 探测不可达（网络/限流），未判定缺失"
        echo "gitee:tag-unreachable" >> "$TMP/failed.txt"
    else
        gitee_rel="$(gitee_api -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/tags/${VERSION}" \
            --data-urlencode "access_token=${GITEE_TOKEN}" || true)"
        GREL_ID="$(python3 -c 'import json,sys
d=json.load(sys.stdin)
if isinstance(d,list): d=d[0] if d else {}
print(d.get("id",""))' <<<"$gitee_rel" 2>/dev/null || true)"
        if [ -n "$GREL_ID" ]; then
            log_info "Gitee release 已存在 (id=${GREL_ID})，对齐元数据…"
            # JSON 失败自动 form 重试：Gitee v5 部分端点对 JSON PATCH 兼容性
            # 差（与 POST 同源，rc9 实证 POST JSON 400）；对齐失败不阻断。
            # 正文仅在确有来源时携带：BODY 空 = 无正文来源，保持既有社区
            # 说明不动（历史回填不得把已发布正文清空）。
            _rel_patch_json="$(python3 -c 'import json,sys
d={"tag_name":sys.argv[1],"name":sys.argv[1],"prerelease":sys.argv[3]=="true"}
if sys.argv[2]: d["body"]=json.loads(sys.argv[2])
print(json.dumps(d))' "$VERSION" "$BODY" "$PRERELEASE")"
            if ! gitee_api -X PATCH -H "Content-Type: application/json" \
                "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}?access_token=${GITEE_TOKEN}" \
                -d "$_rel_patch_json" >/dev/null; then
                _rel_form_args=(
                    --data-urlencode "access_token=${GITEE_TOKEN}"
                    --data-urlencode "name=${VERSION}"
                    --data-urlencode "prerelease=${PRERELEASE}")
                if [ -n "$BODY" ]; then
                    _rel_form_args+=(--data-urlencode "body=$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]))' "$BODY")")
                fi
                curl -sS --connect-timeout 20 "${CURL_STALL[@]}" -X PATCH \
                    "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}" \
                    "${_rel_form_args[@]}" >/dev/null 2>&1 \
                    || { log_warn "Gitee release 元数据对齐失败（不阻断附件上传）"; }
            fi
        else
            log_info "创建 Gitee release ${VERSION}…"
            # 裸 curl + -w %{http_code} 判定（gitee_api 的 -f 吞响应体，
            # 400 无从取证——rc9 实证）。JSON 失败自动 form 编码重试。
            # Gitee v5 创建 release 必填 target_commitish（GitHub 可选；
            # rc9 二次实证缺省 400 {"messages":["target_commitish is
            # missing"]}）。tag 已存在时该字段仅作占位，取仓库默认分支
            # （动态获取防硬编码过时）。
            _GITEE_DEFBRANCH="$(gitee_api -G "https://gitee.com/api/v5/repos/${GITEE_REPO}" \
                --data-urlencode "access_token=${GITEE_TOKEN}" \
                | python3 -c 'import json,sys;print(json.load(sys.stdin).get("default_branch","master"))' 2>/dev/null || echo master)"
            [ -n "$_GITEE_DEFBRANCH" ] || _GITEE_DEFBRANCH=master
            printf '%s' "$(python3 -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"name":sys.argv[1],"body":json.loads(sys.argv[2]),"prerelease":sys.argv[3]=="true","target_commitish":sys.argv[4]}))' "$VERSION" "$BODY_CREATE" "$PRERELEASE" "$_GITEE_DEFBRANCH")" >"$TMP/grel-payload.json"
            _REL_CODE="$(curl -sS --connect-timeout 20 "${CURL_STALL[@]}" -X POST -H "Content-Type: application/json" \
                "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases?access_token=${GITEE_TOKEN}" \
                --data-binary @"$TMP/grel-payload.json" \
                -o "$TMP/grel.out" -w '%{http_code}' 2>"$TMP/grel.err" || true)"
            if [ "${_REL_CODE}" != "200" ] && [ "${_REL_CODE}" != "201" ]; then
                log_warn "Gitee release JSON 创建 HTTP ${_REL_CODE:-?}: $(tail -c 240 "$TMP/grel.out" 2>/dev/null | tr '\n' ' ' || true)"
                log_info "Gitee release form 编码重试…"
                _REL_CODE="$(curl -sS --connect-timeout 20 "${CURL_STALL[@]}" -X POST \
                    "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases" \
                    --data-urlencode "access_token=${GITEE_TOKEN}" \
                    --data-urlencode "tag_name=${VERSION}" \
                    --data-urlencode "name=${VERSION}" \
                    --data-urlencode "body=$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]))' "$BODY_CREATE")" \
                    --data-urlencode "prerelease=${PRERELEASE}" \
                    --data-urlencode "target_commitish=${_GITEE_DEFBRANCH}" \
                    -o "$TMP/grel.out" -w '%{http_code}' 2>"$TMP/grel.err" || true)"
            fi
            # 并发分片竞态：同 tag 的发行版可能刚被另一分片建成，POST 返回
            # 「该标签已经存在发行版」。按 tag 取回 id 继续上传即可，良性竞态
            # 不得记成镜像失败——否则 4 分片并行时总有一片被随机判红。
            if [ "${_REL_CODE}" != "200" ] && [ "${_REL_CODE}" != "201" ] \
                && grep -q '已经存在' "$TMP/grel.out" 2>/dev/null; then
                log_info "Gitee 发行版由并发分片建立，按 tag 取回 id…"
                for _try in 1 2 3 4 5; do
                    gitee_rel="$(gitee_api -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/tags/${VERSION}" \
                        --data-urlencode "access_token=${GITEE_TOKEN}" || true)"
                    GREL_ID="$(python3 -c 'import json,sys
d=json.load(sys.stdin)
if isinstance(d,list): d=d[0] if d else {}
print(d.get("id",""))' <<<"$gitee_rel" 2>/dev/null || true)"
                    [ -n "$GREL_ID" ] && break
                    sleep 3
                done
            fi
            if [ "${_REL_CODE}" = "200" ] || [ "${_REL_CODE}" = "201" ]; then
                GREL_ID="$(python3 -c 'import json,sys
d=json.load(sys.stdin)
print(d.get("id","") if isinstance(d,dict) else "")' <"$TMP/grel.out" 2>/dev/null || true)"
                log_ok "Gitee release 已创建 (id=${GREL_ID})"
            elif [ -n "${GREL_ID:-}" ]; then
                log_ok "Gitee release 已存在，本分片直接续传 (id=${GREL_ID})"
            else
                log_fail "Gitee release 创建失败（HTTP ${_REL_CODE:-?}，错误体尾部如下）"
                tail -c 400 "$TMP/grel.out" 2>/dev/null | sed 's/^/    rel: /' || true
                tail -c 200 "$TMP/grel.err" 2>/dev/null | sed 's/^/    err: /' || true
                echo "gitee:create" >> "$TMP/failed.txt"
            fi
        fi
        if [ -n "${GREL_ID:-}" ]; then
            # 现有附件清单 name/size/id。Gitee v5 默认页长 20，必须显式
            # per_page=100；否则 >20 附件的 release 重跑时只看到前 20 个，
            # 会把其余附件当缺失重复上传（rc10 实证：无参 20 条，per_page=100 28 条）。
            _list_ok=1
            gitee_call -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}/attach_files" \
                --data-urlencode "access_token=${GITEE_TOKEN}" \
                --data-urlencode "per_page=100" \
                | python3 -c 'import json,sys
try:
    for a in json.load(sys.stdin): print(a.get("name",""), a.get("size",""), a.get("id",""))
except Exception:
    pass' > "$TMP/gitee-assets.txt" \
                || { _list_ok=0; : > "$TMP/gitee-assets.txt"; }
            # 清单不可达时禁止盲传：空清单会被当成「全部缺失」，对已存在
            # 附件重名 POST 必得 400，最终把网络故障记成附件失败。此处按
            # 分片失败登记，下一次幂等重跑只补真实缺件。
            if [ "$_list_ok" != "1" ]; then
                log_fail "Gitee 附件清单不可达，本分片跳过上传（禁止盲传）"
                echo "gitee:list" >> "$TMP/failed.txt"
            fi
            if [ "$_list_ok" = "1" ]; then
                for f in "${ASSETS[@]}"; do
                    b="$(basename "$f")"; sz="$(stat -c%s "$f")"
                    existing="$(awk -v n="$b" '$1==n{print $3" "$2; exit}' "$TMP/gitee-assets.txt")"
                    if [ -n "$existing" ]; then
                        eid="${existing%% *}"; esz="${existing##* }"
                        # Gitee 无摘要端点：文本侧车取回比对，大件退化到大小比对。
                        if remote_identical "$f" "$esz" "" gitee_asset_bytes "$b"; then
                            log_ok "Gitee 内容一致（跳过）: ${b}"; continue
                        fi
                        # 内容不一致：删除旧附件后重传，避免留下陈旧附件。
                        log_warn "Gitee 附件需刷新，删除旧附件重传: ${b}"
                        if [ -z "$eid" ] || ! gitee_call -X DELETE \
                            "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}/attach_files/${eid}?access_token=${GITEE_TOKEN}" >/dev/null; then
                            log_warn "Gitee 旧附件删除失败（不阻断），保留原附件: ${b}"; continue
                        fi
                    fi
                    log_info "Gitee 上传: ${b} (${sz}B)"
                    if gitee_call -X POST \
                        -F "access_token=${GITEE_TOKEN}" -F "file=@${f}" \
                        "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}/attach_files" >/dev/null; then
                        log_ok "Gitee 上传完成: ${b}"
                    else
                        log_fail "Gitee 上传失败: ${b}"; echo "gitee:${b}" >> "$TMP/failed.txt"
                    fi
                done
            fi
            # 同名附件去重：Gitee 附件列表不返回体积，历史重复上载（并发分片
            # 各传共享小件）会留下同名多份。按 id 单调递增保留最后一份，删除
            # 其余；删除失败只告警——无论如何不动最后一份，不会删空发行页。
            gitee_call -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}/attach_files" \
                --data-urlencode "access_token=${GITEE_TOKEN}" \
                --data-urlencode "per_page=100" \
                | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
if not isinstance(d,list): d=[]
seen={}
for a in d:
    seen.setdefault(a.get("name",""),[]).append(int(a.get("id",0)))
for v in seen.values():
    if len(v)>1:
        for i in sorted(v)[:-1]: print(i)' > "$TMP/gitee-dupes.txt" 2>/dev/null \
                || { : > "$TMP/gitee-dupes.txt"; log_warn "Gitee 同名附件盘点失败，跳过去重"; }
            while read -r did; do
                [ -n "$did" ] || continue
                if gitee_call -X DELETE \
                    "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}/attach_files/${did}?access_token=${GITEE_TOKEN}" >/dev/null; then
                    log_info "Gitee 同名旧附件已删: id=${did}"
                else
                    log_warn "Gitee 同名旧附件删除失败（保留）: id=${did}"
                fi
            done < "$TMP/gitee-dupes.txt"
            # 上传后体积复核（fail-closed）：POST 2xx 只证明服务端已接收，
            # 不证明字节完整——Gitee 慢链路（实测 ~19KB/s 单连接）大件易在
            # 中途被对端截断而仍回成功，镜像页要到下次重跑才发现缺字节。
            # 回读 attach_files（per_page=100）按本分片 ASSETS 逐件比对
            # size，缺件或体积不符一律判红，由幂等重跑删除重传补齐。
            if [ "$_list_ok" = "1" ]; then
                _vok=1
                gitee_call -G "https://gitee.com/api/v5/repos/${GITEE_REPO}/releases/${GREL_ID}/attach_files" \
                    --data-urlencode "access_token=${GITEE_TOKEN}" \
                    --data-urlencode "per_page=100" \
                    | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(2)
if not isinstance(d,list): sys.exit(2)
for a in d: print(a.get("name",""), a.get("size",""))' > "$TMP/gitee-verify.txt" \
                    || _vok=0
                if [ "$_vok" != "1" ]; then
                    log_fail "Gitee 附件体积复核不可达（网络/限流）"
                    echo "gitee:verify" >> "$TMP/failed.txt"
                else
                    _vbad=0
                    for f in "${ASSETS[@]}"; do
                        b="$(basename "$f")"; sz="$(stat -c%s "$f")"
                        rsz="$(awk -v n="$b" '$1==n{print $2; exit}' "$TMP/gitee-verify.txt")"
                        if [ -z "$rsz" ]; then
                            log_fail "Gitee 复核缺件: ${b}"
                            echo "gitee:${b}" >> "$TMP/failed.txt"; _vbad=$((_vbad + 1))
                        elif [ "$rsz" != "$sz" ]; then
                            log_fail "Gitee 复核体积不符: ${b}（本地 ${sz}B / 远端 ${rsz}B，疑似截断）"
                            echo "gitee:${b}" >> "$TMP/failed.txt"; _vbad=$((_vbad + 1))
                        fi
                    done
                    # 通过时必须留一条正向回执：静默成功与「本段未执行」在
                    # 日志上无法区分，发布复盘会失去该判据是否生效的证据。
                    if [ "$_vbad" -eq 0 ]; then
                        log_ok "Gitee 体积复核通过: ${#ASSETS[@]} 件"
                    fi
                fi
            fi
        fi
    fi
else
    if [ "$DRY_RUN" = "1" ]; then
        log_info "DRY-RUN: 跳过 Gitee 镜像（${#ASSETS[@]} 个附件）"
    elif [ "${SKIP_GITEE:-0}" = "1" ]; then
        log_info "SKIP_GITEE=1: 跳过 Gitee 段（由 mirror-release.yml 后台幂等补齐）"
    else
        log_fail "缺 GITEE_TOKEN"; echo "gitee:no-token" >> "$TMP/failed.txt"
    fi
fi

# ─── 镜像面版本保留（发布先落地，窗口后收敛；fail-soft 不入 failed.txt）───
# SKIP_PRUNE=1：分片并行镜像时只由主片收敛窗口。多片并发删除同一超窗
# Release 只会换来 404 噪声，并成倍放大列举/删除 API 的配额消耗。
if [ "${SKIP_PRUNE:-0}" = "1" ]; then
    log_info "SKIP_PRUNE=1: 跳过镜像面版本保留（由主片统一收敛）"
else
    mirror_prune_face
fi

# ─── 汇总（fail-closed）────────────────────────────────────────────────────
if [ -f "$TMP/failed.txt" ] && [ -s "$TMP/failed.txt" ]; then
    log_fail "镜像存在失败项（修复后重跑，幂等续传）:"
    sed 's/^/  /' "$TMP/failed.txt"
    exit 1
fi
log_ok "发布镜像完成: ${VERSION} → GitHub ${GITHUB_REPO} + Gitee ${GITEE_REPO}"
