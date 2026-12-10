#!/usr/bin/env bash
#
# install-brew-deps.sh — macOS 构建依赖安装的有界执行（build-test / release 同源）
#
# 背景：brew 安装块此前在两处工作流各写一份字面量，且无任何时限。2026-12-10
# 的 macOS Intel 门禁腿上，该步自起跑后 48 分钟无任何进展，job 级 90 分钟
# 超时成为唯一出口——门禁结论因此被取消，发行平面的 ci-green 被判红，而失败
# 现场（哪条 formula、卡在下载还是编译）在日志里无法区分。依赖安装是外部
# 网络与共享 runner 状态的函数，不能把「能否出结论」交给一个无界的子进程。
#
# 处置：单次安装加看门狗上限，失败即转有界失败并重试；每次失败先落 brew
# 版本、配置与最新安装日志尾部，使下一次异常有据可查。超时只能由调用方
# 的 job 级 timeout 兜底，本脚本不自设工作流级超时。
#
# 用法: install-brew-deps.sh [pkg ...]
#   缺省包集与历史两处调用点一致（13 件），保持单一来源。
# 环境: AIRY_BREW_ATTEMPTS 尝试次数（默认 2）
#       AIRY_BREW_TIMEOUT  单次上限秒数（默认 1500）

set -uo pipefail

ATTEMPTS="${AIRY_BREW_ATTEMPTS:-2}"
BUDGET="${AIRY_BREW_TIMEOUT:-1500}"
if [ "$#" -gt 0 ]; then
  PKGS=("$@")
else
  PKGS=(cmake ninja pkgconf sqlite cjson curl openssl zlib zstd \
        libmicrohttpd libwebsockets libevent nghttp2)
fi

# 自动更新会拉 homebrew-core 全量索引，是共享 runner 上最不确定的一段网络
# 等待；依赖集固定，镜像自带 formula 已足够，关掉以换取确定性。
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_ENV_HINTS=1

command -v brew >/dev/null 2>&1 || { echo "::error::brew missing on this runner"; exit 1; }
[ -n "$BUDGET" ] && [ "$BUDGET" -gt 0 ] 2>/dev/null || { echo "::error::bad AIRY_BREW_TIMEOUT='$BUDGET'"; exit 1; }

# 共享 runner 上前一次被中断的 brew 事务会在暂存区留下半成品，重入报
# "File exists"。暂存区可丢弃，清掉后重装，避免代码无变化却因宿主机状态变红。
stage="$(brew --prefix)/var/homebrew/tmp/.cellar"
if [ -d "$stage" ]; then rm -rf "$stage"; fi

dump_state() {
  echo "::group::brew state ($1)"
  brew --version 2>&1 | head -2 || true
  brew config 2>&1 | head -20 || true
  logs="$HOME/Library/Logs/Homebrew"
  if [ -d "$logs" ]; then
    newest="$(ls -1t "$logs" 2>/dev/null | head -1)"
    echo "latest brew log: ${newest:-none}"
    if [ -n "${newest:-}" ] && [ -f "$logs/$newest" ]; then
      tail -n 40 "$logs/$newest" || true
    fi
  fi
  echo "::endgroup::"
}

for i in $(seq 1 "$ATTEMPTS"); do
  echo "brew install (attempt $i/$ATTEMPTS, bound ${BUDGET}s): ${PKGS[*]}"
  # macOS 无 GNU timeout；perl 的 alarm 在 execve 后仍然有效（进程定时器
  # 不被 exec 清除），用于把无输出挂死转成有界失败。
  perl -e 'alarm shift; exec @ARGV' "$BUDGET" brew install "${PKGS[@]}"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "brew deps satisfied"
    exit 0
  fi
  echo "::warning::brew install attempt $i failed (rc=$rc)"
  dump_state "attempt $i"
  if [ "$i" -lt "$ATTEMPTS" ]; then sleep 10; fi
done

echo "::error::brew deps unavailable after $ATTEMPTS attempts"
exit 1
