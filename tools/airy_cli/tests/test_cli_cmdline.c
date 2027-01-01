// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file test_cli_cmdline.c
 * @brief CLI 命令分发匹配行为测试（社区反馈②：CLI 指令不清晰）。
 *
 * 锁死分发形态：精确命中 → 唯一前缀缩写放行 → 多义拒绝并列候选 →
 * 未知命令提示 → 非 / 输入落回对话。重点回归旧实现的两处静默改道：
 * 任何单字符输入（如 "/t"）误触首条命令、短一字符输入（如 "/tu"）
 * 直触 /tui、尾部多字符（如 "/statusx"）误触 /status。
 *
 * 命令实现以 cli_cmd_stubs.c 桩承接（quit/tui 桩置 ctx 标志，据此断
 * 言分发去向）；对 stdout 的提示文案不做内容断言。
 */

#include "cli_internal.h"
#include "cli_exit.h"

#include <stdio.h>
#include <string.h>

#define CHECK(cond)                                                                       \
    do {                                                                                  \
        if (!(cond)) {                                                                    \
            printf("    FAIL: %s (line %d)\n", #cond, __LINE__);                          \
            return 1;                                                                     \
        }                                                                                 \
    } while (0)

/* ctx 形态与 cli_internal.h cli_cmd_ctx_t 一致（quit/switch_tui 均为
 * int* 指针，cmd 桩经指针回写标志）——此前测试误传双 int 结构体，
 * 桩对越界偏移解引用导致 SIGSEGV，本形态即为该事故的回归锁。 */
static int run(const char *input, int *quit, int *switch_tui)
{
    *quit = 0;
    *switch_tui = 0;
    cli_cmd_ctx_t ctx = {quit, switch_tui};
    return cli_dispatch_command(input, &ctx);
}

static int test_exact_hits(void)
{
    printf("  test_exact_hits...\n");
    int quit = 0, tui = 0;

    CHECK(run("/tui", &quit, &tui) == 1);
    CHECK(tui == 1);
    CHECK(quit == 0);

    CHECK(run("/quit", &quit, &tui) == 1);
    CHECK(quit == 1);
    CHECK(tui == 0);

    /* 带参数的精确命中：命令词与参数正确分离（help 桩无副作用） */
    CHECK(run("/help orch", &quit, &tui) == 1);
    CHECK(quit == 0 && tui == 0);

    printf("    PASSED\n");
    return 0;
}

/* 社区反馈②实锤回归："/t" 旧实现以首字节 '/' 与首条命令恒等而误触
 * /help，"/tu" 短一字符直触 /tui。新形态：/t 多义拒绝（不动任何命令），
 * /tu 唯一前缀放行 /tui。 */
static int test_prefix_disambiguation(void)
{
    printf("  test_prefix_disambiguation...\n");
    int quit = 0, tui = 0;

    CHECK(run("/t", &quit, &tui) == 1);
    CHECK(tui == 0);
    CHECK(quit == 0);

    CHECK(run("/tu", &quit, &tui) == 1);
    CHECK(tui == 1);

    /* 尾部多字符不得误触被前缀的命令 */
    CHECK(run("/statusx", &quit, &tui) == 1);
    CHECK(run("/quitz", &quit, &tui) == 1);
    CHECK(quit == 0 && tui == 0);

    /* 缩写命中 needs_args 命令且无参：缺参提示，不执行 */
    CHECK(run("/orc", &quit, &tui) == 1);
    CHECK(quit == 0 && tui == 0);

    printf("    PASSED\n");
    return 0;
}

static int test_unknown_and_fallthrough(void)
{
    printf("  test_unknown_and_fallthrough...\n");
    int quit = 0, tui = 0;

    CHECK(run("/nosuch_cmd", &quit, &tui) == 1);
    CHECK(quit == 0);

    CHECK(run("hello world", &quit, &tui) == 0);

    printf("    PASSED\n");
    return 0;
}

static int test_lookup_helpers(void)
{
    printf("  test_lookup_helpers...\n");

    CHECK(cli_cmd_exact("/tui") != NULL);
    CHECK(cli_cmd_exact("/tu") == NULL);
    CHECK(cli_cmd_exact("/nope") == NULL);

    const cli_command_t *out = NULL;
    CHECK(cli_cmd_prefix("/tu", &out) == 1);
    CHECK(out != NULL && strcmp(out->name, "/tui") == 0);

    CHECK(cli_cmd_prefix("/t", &out) > 1);
    CHECK(cli_cmd_prefix("/nosuch_cmd", &out) == 0);

    char tok[CLI_CMD_TOK_MAX];
    cli_cmd_token("/orch build the thing", tok, sizeof(tok));
    CHECK(strcmp(tok, "/orch") == 0);
    cli_cmd_token("/quit", tok, sizeof(tok));
    CHECK(strcmp(tok, "/quit") == 0);

    printf("    PASSED\n");
    return 0;
}

/* usage 字段完备性（社区反馈②：缺参提示与 /help <cmd> 的权威用法源） */
static int test_usage_table(void)
{
    printf("  test_usage_table...\n");
    size_t n = cli_commands_count();
    /* 0.1.21：D-9 /jobs 入表 34，显式任务入口 /task 入表后为 35。表增删
     * 必须同步本处，作为命令面变更的显式评审点。 */
    CHECK(n == 35);
    for (size_t i = 0; i < n; i++) {
        CHECK(CLI_COMMANDS[i].usage != NULL);
        CHECK(CLI_COMMANDS[i].usage[0] == '/');
        CHECK(CLI_COMMANDS[i].fn != NULL);
    }
    CHECK(CLI_EXIT_OK == 0 && CLI_EXIT_RUN == 1 && CLI_EXIT_USAGE == 2);
    CHECK(CLI_EXIT_CONN == 3 && CLI_EXIT_PROTO == 4);
    CHECK(strcmp(cli_exit_doc(CLI_EXIT_USAGE), "用法错误") == 0);
    CHECK(strcmp(cli_exit_doc(CLI_EXIT_CONN), "无法连接网关") == 0);
    printf("    PASSED\n");
    return 0;
}

/* 0.1.21 A-6：paths 自证子命令的 CLI 契约。仅裸词位（非 -p 提示词）
 * 才走子命令；成功按「已输出」返回 1，未知参数按用法错误返回 2。 */
static int test_paths_subcommand(void)
{
    printf("  test_paths_subcommand...\n");
    char a0[] = "airy_cli", a1[] = "paths", a2[] = "--bogus", a3[] = "-p";
    char a4[] = "--json";
    char *ok[] = {a0, a1};
    char *js[] = {a0, a1, a4};
    char *bad[] = {a0, a1, a2};
    char *prompt[] = {a0, a3, a1};
    const char *pp = NULL;

    g_cli_print_mode = 0;
    CHECK(cli_parse_args(2, ok, &pp) == 1);
    CHECK(cli_parse_args(3, js, &pp) == 1);
    CHECK(cli_parse_args(3, bad, &pp) == 2);

    /* -p paths：呈现模式下的裸词是提示词，必须落回对话（返回 0） */
    g_cli_print_mode = 0;
    CHECK(cli_parse_args(3, prompt, &pp) == 0);
    CHECK(pp != NULL && strcmp(pp, "paths") == 0);
    g_cli_print_mode = 0;

    printf("    PASSED\n");
    return 0;
}

/* 0.1.21 D-15：--events ndjson 的线格式与 stdout 归属。事件模式独占
 * stdout，裸词位一律按 prompt 处理（子命令不得抢占），与 --tui/--json
 * 同用按用法错误拒绝。 */
static int test_events_args(void)
{
    printf("  test_events_args...\n");
    char a0[] = "airy_cli", a1[] = "--events", a2[] = "ndjson";
    char a3[] = "json", a4[] = "--json", a5[] = "--tui", a6[] = "hello";
    char a7[] = "paths", a8[] = "--quiet";
    char *ok[] = {a0, a1, a2};
    char *miss[] = {a0, a1};
    char *bad[] = {a0, a1, a3};
    char *js[] = {a0, a1, a2, a4};
    char *tui[] = {a0, a1, a2, a5};
    char *pr[] = {a0, a1, a2, a6};
    char *sub[] = {a0, a1, a2, a7};
    char *quiet[] = {a0, a1, a2, a8};
    const char *pp = NULL;

    /* 事件模式无 prompt 时落回事件会话（返回 0），由 stdin 帧驱动。 */
    g_cli_events_mode = 0;
    g_cli_quiet = 0;
    g_cli_print_mode = 0;
    g_cli_json_mode = 0;
    g_cli_tui_mode = 0;
    CHECK(cli_parse_args(3, ok, &pp) == 0);
    CHECK(g_cli_events_mode == 1);
    CHECK(pp == NULL);

    g_cli_events_mode = 0;
    pp = NULL;
    CHECK(cli_parse_args(2, miss, &pp) == 2);
    CHECK(cli_parse_args(3, bad, &pp) == 2);

    g_cli_json_mode = 0;
    CHECK(cli_parse_args(4, js, &pp) == 2);
    g_cli_json_mode = 0;
    CHECK(cli_parse_args(4, tui, &pp) == 2);
    g_cli_tui_mode = 0;

    /* 裸词是 prompt（返回 0 落回会话），子命令不得在事件模式生效 */
    g_cli_events_mode = 0;
    pp = NULL;
    CHECK(cli_parse_args(4, pr, &pp) == 0);
    CHECK(pp != NULL && strcmp(pp, "hello") == 0);

    g_cli_events_mode = 0;
    pp = NULL;
    CHECK(cli_parse_args(4, sub, &pp) == 0);
    CHECK(pp != NULL && strcmp(pp, "paths") == 0);

    g_cli_events_mode = 0;
    g_cli_quiet = 0;
    pp = NULL;
    CHECK(cli_parse_args(4, quiet, &pp) == 0);
    CHECK(g_cli_quiet == 1);

    g_cli_events_mode = 0;
    g_cli_quiet = 0;
    char a9[] = "--timeout", a10[] = "5";
    char *tmo[] = {a0, a9, a10, a1, a2, a6};
    pp = NULL;
    CHECK(cli_parse_args(6, tmo, &pp) == 0);
    CHECK(g_cli_events_mode == 1);
    CHECK(pp != NULL && strcmp(pp, "hello") == 0);
    g_cli_events_mode = 0;

    g_cli_events_mode = 0;
    g_cli_quiet = 0;
    g_cli_print_mode = 0;
    g_cli_json_mode = 0;
    g_cli_tui_mode = 0;
    printf("    PASSED\n");
    return 0;
}

/* 0.1.21 残余边界：-p 任务模式非交互 GCCP 答案入口。仅 -p 可用，
 * 必须携带 JSON 对象；解析后注入 task.submit_stream 的 gccp_answers。 */
static int test_gccp_args(void)
{
    printf("  test_gccp_args...\n");
    char a0[] = "airy_cli", a1[] = "--gccp-answers";
    char a2[] = "{\"goal\":\"g\",\"context\":\"c\",\"constraints\":\"k\",\"plan\":\"p\"}";
    char a3[] = "-p", a4[] = "task", a5[] = "nope";
    char *ok[] = {a0, a1, a2, a3, a4};
    char *miss[] = {a0, a3, a1};
    char *bad[] = {a0, a1, a5, a3};
    char *nop[] = {a0, a1, a2, a4};
    const char *pp = NULL;

    g_cli_print_mode = 0;
    g_cli_gccp_answers = NULL;
    CHECK(cli_parse_args(5, ok, &pp) == 0);
    CHECK(g_cli_gccp_answers != NULL && strcmp(g_cli_gccp_answers, a2) == 0);
    CHECK(pp != NULL && strcmp(pp, "task") == 0);

    g_cli_print_mode = 0;
    g_cli_gccp_answers = NULL;
    CHECK(cli_parse_args(3, miss, &pp) == 2);
    CHECK(cli_parse_args(4, bad, &pp) == 2);
    CHECK(cli_parse_args(4, nop, &pp) == 2);

    g_cli_print_mode = 0;
    g_cli_gccp_answers = NULL;
    printf("    PASSED\n");
    return 0;
}

/* -p 任务模式非交互成功判据入口：仅 -p 可用，需 JSON 数组或对象。 */
static int test_crit_args(void)
{
    printf("  test_crit_args...\n");
    char a0[] = "airy_cli", a1[] = "--success-criteria";
    char a2[] = "[{\"type\":\"file\",\"path\":\"out/result.txt\",\"contains\":\"done\"}]";
    char a3[] = "-p", a4[] = "task", a5[] = "nope";
    char *ok[] = {a0, a1, a2, a3, a4};
    char *miss[] = {a0, a3, a1};
    char *bad[] = {a0, a1, a5, a3};
    char *nop[] = {a0, a1, a2, a4};
    const char *pp = NULL;

    g_cli_print_mode = 0;
    g_cli_success_criteria = NULL;
    CHECK(cli_parse_args(5, ok, &pp) == 0);
    CHECK(g_cli_success_criteria != NULL &&
          strcmp(g_cli_success_criteria, a2) == 0);
    CHECK(pp != NULL && strcmp(pp, "task") == 0);

    g_cli_print_mode = 0;
    g_cli_success_criteria = NULL;
    CHECK(cli_parse_args(3, miss, &pp) == 2);
    CHECK(cli_parse_args(4, bad, &pp) == 2);
    CHECK(cli_parse_args(4, nop, &pp) == 2);

    g_cli_print_mode = 0;
    g_cli_success_criteria = NULL;
    printf("    PASSED\n");
    return 0;
}

/* 用例返回值必须聚合成进程退出码：旧 main 逐个调用却丢弃返回值，
 * 断言失败仍打印 ALL PASSED，门禁形同虚设（--events 静默退出即由此
 * 漏检）。 */
int main(void)
{
    int fail = 0;

    printf("test_cli_cmdline:\n");
    fail |= test_exact_hits();
    fail |= test_prefix_disambiguation();
    fail |= test_unknown_and_fallthrough();
    fail |= test_lookup_helpers();
    fail |= test_usage_table();
    fail |= test_paths_subcommand();
    fail |= test_events_args();
    fail |= test_gccp_args();
    fail |= test_crit_args();
    if (fail) {
        printf("FAILURES\n");
        return 1;
    }
    printf("ALL PASSED\n");
    return 0;
}
