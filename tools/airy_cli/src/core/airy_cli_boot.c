// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file airy_cli_boot.c
 * @brief CLI 启动阶段：终端装配、模型页头、网关探针、自愈守护与日志落盘。
 *
 * 自 main.c 入口阶段化拆出（0.1.21 G24）：cli_boot_term 完成改性点、主题、
 * 标题、路径、日志级别与 SIGINT 取消钩子；cli_boot_models 装载三档模型名；
 * cli_boot_probe 做网关可达性探针；cli_boot_heal 按环境开关初始化守护生命
 * 周期；cli_boot_log 把 stderr 落到 airy_cli.log；cli_stdio_tty 判定交互
 * 宿主。父死联动 cli_bind_pdeath 与主循环仍在 main.c。
 */

#include "cli_internal.h"
#include "cli_gw.h"
#include "airy_cli_boot.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <io.h>
#else
#include <unistd.h>
#include <signal.h>
#endif

/* 会话开始时刻（TUI 状态栏耗时计算；交互模式才有意义）。 */
static uint64_t g_session_start_ms;

#if !defined(_WIN32)
static void cli_sigint_handler(int sig)
{
    (void)sig;
    g_cli_cancel = 1;
}

/* stderr 落盘：交互与 TTY 下的 -p 统一进 airy_cli.log；失败回退终端直连。 */
static void cli_boot_log(void)
{
    char logpath[512];
    const char *logdir;
    FILE *lf;

    if (g_cli_print_mode && !isatty(STDERR_FILENO))
        return;
    logdir = airy_log_dir();
    if (airy_mkdir_p(logdir) != 0) {
        fprintf(stderr, "[airy_cli] 无法创建日志目录: %s（stderr 将直连终端）\n", logdir);
        return;
    }
    snprintf(logpath, sizeof(logpath), "%s/airy_cli.log", logdir);
    lf = fopen(logpath, "a");
    if (!lf) {
        fprintf(stderr, "[airy_cli] 无法打开日志文件: %s（stderr 将直连终端）\n", logpath);
        return;
    }
    fflush(stderr);
    dup2(fileno(lf), STDERR_FILENO);
    fclose(lf);
}
#endif

/* 终端装配：改性点、主题、标题、路径、日志级别与 SIGINT 取消钩子。 */
void cli_boot_term(void)
{
    cli_term_init();
#ifndef _WIN32
    cli_term_crash_guard_install(); /* T-19：崩溃前还原终端改性 */
#endif
    cli_theme_init();
    cli_term_title("AgentRT · airy_cli");
    (void)airy_paths_init();
    log_set_module_level("*", LOG_LEVEL_ERROR);
#if !defined(_WIN32)
    {
        struct sigaction sa;

        __builtin_memset(&sa, 0, sizeof(sa));
        sa.sa_handler = cli_sigint_handler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        sigaction(SIGINT, &sa, NULL);
    }
    cli_boot_log();
#endif
    g_session_start_ms = cli_now_ms();
}

/* 模型面：三档模型名装载到页头与系统横幅（空串归一为 NULL）。 */
void cli_boot_models(void)
{
    char s2[128], verify[128], expert[128];
    const char *p_s2, *p_vf, *p_ex;

    cli_think_cfg_load(s2, sizeof(s2), verify, sizeof(verify),
                       expert, sizeof(expert));
    p_s2 = s2[0] ? s2 : NULL;
    p_vf = verify[0] ? verify : NULL;
    p_ex = expert[0] ? expert : NULL;
    cli_print_system_header(p_s2, p_vf, p_ex);
}

/* 0.1.16 B2 (design §5.2): the CLI is a pure gateway client — no
 * in-process microkernel (airy_init() withdrawn, 2026-09-14 ruling).
 * Boot evidence is a gateway reachability probe (HTTP /health); the
 * retired "badge=0 degraded" concept no longer applies: offline gateway
 * only means calls will fail until it is up, not a degraded kernel.
 * 证据走 stderr：main() 把模块级别钉在 LOG_LEVEL_ERROR，INFO/WARN 会被静默。 */
void cli_boot_probe(void)
{
    if (cli_gw_health(2000) == 1)
        fprintf(stderr, "[airy_cli] gateway reachable - client mode ready\n");
    else
        fprintf(stderr, "[airy_cli] gateway unreachable -"
                        " calls will fail until it is up\n");
}

/* 自愈守护：显式开启才接管守护进程生命周期（AIRY_SELF_HEAL[_AGENTS]）。 */
void cli_boot_heal(void)
{
    const char *sh = getenv("AIRY_SELF_HEAL");
    const char *agents = getenv("AIRY_SELF_HEAL_AGENTS");

    if ((sh && sh[0] && strcmp(sh, "0") != 0) || (agents && agents[0]))
        cli_daemon_lifecycle_init(agents);
}

/* 交互宿主选择（S30-P0-2）：默认 Rust TUI 需要真终端；管道/重定向下
 * 落回行式前端，避免无参数启动在脚本里被全屏渲染阻塞。 */
int cli_stdio_tty(void)
{
#ifdef _WIN32
    return _isatty(_fileno(stdin)) && _isatty(_fileno(stdout));
#else
    return isatty(STDIN_FILENO) && isatty(STDOUT_FILENO);
#endif
}
