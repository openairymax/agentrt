#!/usr/bin/env bash
#
# assert-ci-green.sh — 断言门禁工作流在指定 commit 上判绿（快照同源）
#
# 背景（0.1.20）：release 平面原先对目标 commit 从未经过门禁就聚合发行物，
# 于是「门禁验证的树」与「发行装配的树」可以完全不同一——上游一推进即分叉，
# 而发行物不可复现。装配输入的 pin 已由 init-submodules.sh 收敛到
# lf-gate-fixture 的单点声明，本脚本补齐另一半：被发布的 commit 本身必须是
# 门禁实际跑过并判绿的 commit。
#
# 判据（fail-closed）：GATES 内每个工作流都必须在 head_sha 上有一条 push、
# workflow_dispatch 或 repository_dispatch 事件运行，且其终态 conclusion 为
# success。据此：
#   - 无运行 → 补验或判红。该 commit 从未被门禁验证：非某次 push 的 tip，
#     或纯文档变更被 paths-ignore 跳过。发行由 tag push 触发，tag 已指向同一
#     棵树，脚本在该 tag ref 上以 workflow_dispatch 补验（同一工作流、同一棵
#     树，仅触发方式不同），非 tag 上下文无补验基准，维持判红。
#   - 已补验但短时间内仍无运行记录 → 轮询至宽限期满。派发到入队有秒级延迟，
#     不能把「尚未登记」误判为「从未验证」。
#   - 有运行但未终态 → 轮询等待至 deadline。tag 常紧随 main push 打出，
#     此时门禁仍在跑；等待使「打 tag」无需人工择时。
#   - 终态非 success（含 cancelled）→ 红。同一 sha 的运行被更新的 push 顶掉
#     而取消，说明该 sha 已非受检前沿，不得据此发行。
#
# 用法: assert-ci-green.sh <sha> [deadline_min] [workflow.yml ...]
#   deadline_min 默认 240；workflow.yml 缺省为 build-test.yml quality-gate.yml
#   sanitizers.yml codegen-check.yml commit-audit.yml（本仓发版必过的门禁平面，
#   严禁在 workflow 内复制此清单）。
# 依赖: gh CLI + GH_TOKEN/GITHUB_TOKEN（读需 actions:read，补验需
#       actions:write） + GITHUB_REPOSITORY。

set -uo pipefail

SHA="${1:?usage: assert-ci-green.sh <sha> [deadline_min] [workflow.yml ...]}"
DEADLINE_MIN="${2:-240}"
GATES=("${@:3}")
if [ "${#GATES[@]}" -eq 0 ]; then
  GATES=(build-test.yml quality-gate.yml sanitizers.yml codegen-check.yml commit-audit.yml)
fi
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY missing}"
TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"

# 补验基准：仅 tag 上下文成立。tag 由 release.yml 的 push 触发产生，必然指向
# 本次发行树；要求本地检出 HEAD 与待验 SHA 一致，避免「tag 名字对、树不对」。
DISPATCH_REF=""
if [ "${GITHUB_REF_TYPE:-}" = "tag" ] && [ -n "${GITHUB_REF_NAME:-}" ]; then
  if [ "$(git rev-parse HEAD 2>/dev/null)" = "$SHA" ]; then
    DISPATCH_REF="${GITHUB_REF_NAME}"
  fi
fi
declare -A DISPATCHED=()
declare -A DISPATCH_AT=()
GRACE_SEC=900

die() {
  echo "::error::$*"
  exit 1
}

[ "${#SHA}" -ge 40 ] || die "sha '$SHA' is not a full commit id"
command -v gh >/dev/null 2>&1 || die "gh CLI not available on this runner"
[ -n "$TOKEN" ] || die "GH_TOKEN/GITHUB_TOKEN missing (need actions:read)"

# 该 sha 上某门禁工作流的最新重验运行状态，输出
# "<status> <conclusion>"，无运行输出 "absent -"。head_sha 交由 API 侧
# 过滤，event 侧排除 PR 运行（其 head_sha 为 PR 头，非本仓 push 面）。
# repository_dispatch 与 workflow_dispatch 同为 quality-gate.yml 声明的
# 「同 sha 补验」通道：伞仓侧令牌只持有仓库写权限，workflow_dispatch 被
# 拒，重入闸只能走 repository_dispatch（见该工作流 on: 注释）。此前只认
# push/workflow_dispatch，SSoT（tools 账本）修正后的补验绿被无视，发行
# 平台永远停在旧的红上——0.1.21 第三轮重发实证（门禁红由 tools 基线滞后
# 引起，修正后以 repository_dispatch 补验判绿，ci-green 仍判红）。
gate_state() {
  gh api "repos/$REPO/actions/workflows/$1/runs" \
    -X GET -f head_sha="$SHA" -f per_page=100 \
    --jq '[.workflow_runs[] | select(.event == "push" or .event == "workflow_dispatch"
            or .event == "repository_dispatch")] |
           if length == 0 then "absent -"
           else (.[0].status + " " + (.[0].conclusion // "-")) end'
}

# 在 tag ref 上补验一个缺席的门禁。派发只做一次；成功返回 0。
dispatch_gate() {
  local wf="$1"
  gh api -X POST "repos/$REPO/actions/workflows/$wf/dispatches" \
    -f ref="$DISPATCH_REF" >/dev/null 2>&1 || {
    echo "::error::cannot dispatch $wf on ref '$DISPATCH_REF' (need actions:write)"
    return 1
  }
  DISPATCHED["$wf"]=1
  DISPATCH_AT["$wf"]="$(date +%s)"
  echo "gate: $wf has no run at $(printf '%.7s' "$SHA"); dispatched on ref $DISPATCH_REF"
}

# 缺席裁决：tag 上下文补验并等待；非 tag 上下文判红。
absent_gate() {
  local wf="$1" now
  now="$(date +%s)"
  if [ -n "${DISPATCHED[$wf]:-}" ]; then
    if [ $(( now - DISPATCH_AT[$wf] )) -lt "$GRACE_SEC" ]; then
      echo "gate: $wf dispatched, awaiting run registration"
      return 2
    fi
    echo "::error::$wf dispatched on '$DISPATCH_REF' but no run appeared within ${GRACE_SEC}s"
    return 1
  fi
  if [ -n "$DISPATCH_REF" ]; then
    dispatch_gate "$wf" || return 1
    return 2
  fi
  echo "::error::no push run of $wf at $SHA — gate never verified it"
  echo "  release the commit the gates actually ran on, or tag it so this"
  echo "  script can dispatch the same workflows at the tag ref"
  return 1
}

# 单轮全量裁决：0=全绿 1=判红（含无运行/状态异常） 2=仍有运行在途。
check_once() {
  local wf st all_done=1 rc
  for wf in "${GATES[@]}"; do
    st=$(gate_state "$wf") || { echo "::error::cannot query $wf at $SHA"; return 1; }
    case "$st" in
      'completed success') echo "gate: $wf green @ $(printf '%.7s' "$SHA")" ;;
      'absent -')
        absent_gate "$wf"
        rc=$?
        [ "$rc" = 1 ] && return 1
        all_done=0
        ;;
      # pending/waiting：运行已登记但尚未取得执行槽（并发组或宿主容量），
      # 与排队同义，必须等待而非判红。0.1.21 重发实证：tag ref 上补验的
      # 构建腿在发行构建占用池时状态为 pending，旧分支落入 not green。
      'in_progress -' | 'queued -' | 'requested -' | 'pending -' | 'waiting -')
        all_done=0
        ;;
      *)
        echo "::error::$wf at $SHA is not green: '$st'"
        return 1
        ;;
    esac
  done
  [ "$all_done" = 1 ] && return 0
  return 2
}

deadline=$(( $(date +%s) + DEADLINE_MIN * 60 ))
while :; do
  check_once
  rc=$?
  [ "$rc" = 0 ] && { echo "ci-green: all gates green at $SHA"; exit 0; }
  [ "$rc" = 1 ] && exit 1
  [ "$(date +%s)" -ge "$deadline" ] &&
    die "gates not conclusive within ${DEADLINE_MIN}min at $SHA"
  echo "ci-green: gates still running, next poll in 60s"
  sleep 60
done
