// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_cmds.c
 * @brief airy_cli builtin command domain: /help /clear /status /quit.
 *
 * Local daemon-independent commands: command list (walks CLI_COMMANDS),
 * clear screen and chat context, quit flag, and the TUI switch.
 * /chain 与 /hall 的视图与审计在 cli_cmd_chain.c（0.1.21 G24 拆出，
 * 两者共用链事件字段取值器）；daemon 相关命令（/daemons /rpc 等）
 * 在 daemon_cmds.c。
 */

#include "cli_internal.h"
#include "cli_gw.h"
#include "cli_gw_json.h"

#include <stdio.h>
#include <string.h>

int cmd_help(const char *arg, void *ctx)
{
    (void)ctx;
    /* /help <cmd>：单命令用法查询（社区反馈②）——精确/唯一缩写命中
     * 展示描述与 usage 权威参数形态；多义并列候选交用户裁决；未知命令
     * 显式提示。匹配形态与 cli_dispatch_command 完全一致。 */
    if (arg && arg[0]) {
        char tok[CLI_CMD_TOK_MAX];
        cli_cmd_token(arg, tok, sizeof(tok));
        const cli_command_t *cmd = cli_cmd_exact(tok);
        if (cmd) {
            cli_outf("  %s%s%s  %s\n", cli_c(CLR_CYAN), cmd->name,
                   cli_c(CLR_RESET), cmd->desc);
            cli_outf("  用法：%s\n", cmd->usage);
            return 0;
        }
        int hits = cli_cmd_prefix(tok, &cmd);
        if (hits == 1) {
            cli_outf("  （%s 为 %s%s%s 缩写）\n", tok, cli_c(CLR_CYAN),
                   cmd->name, cli_c(CLR_RESET));
            cli_outf("  %s  %s\n", cmd->name, cmd->desc);
            cli_outf("  用法：%s\n", cmd->usage);
            return 0;
        }
        if (hits > 1) {
            cli_cmd_list(tok);
            return 0;
        }
        cli_outf("  %s未知命令%s %s，输入 %s/help%s 查看全部命令。\n",
               cli_c(CLR_YELLOW), cli_c(CLR_RESET), tok, cli_c(CLR_CYAN),
               cli_c(CLR_RESET));
        return 0;
    }
    /* 分组顺序与 CLI_CAT_* 枚举一致（会话/系统/资源/安全） */
    static const struct {
        cli_cmd_category_t cat;
        const char        *title;
    } groups[] = {
        {CLI_CAT_SESSION, "会话"},
        {CLI_CAT_SYSTEM, "系统"},
        {CLI_CAT_RESOURCE, "资源"},
        {CLI_CAT_SECURITY, "安全"},
    };
    cli_print_status("Super Agent", "可用命令（按类别）");
    size_t ncmds = cli_commands_count();
    for (size_t g = 0; g < sizeof(groups) / sizeof(groups[0]); g++) {
        cli_outf("  ── %s ──\n", groups[g].title);
        for (size_t i = 0; i < ncmds; i++) {
            if (CLI_COMMANDS[i].category != groups[g].cat)
                continue;
            cli_outf("    %-8s  %s\n", CLI_COMMANDS[i].name, CLI_COMMANDS[i].desc);
        }
    }
    cli_print_status("Super Agent", "普通输入直接对话或下达任务指令。");
    cli_outf("  快捷键：F8 全屏↔行渲染切换 · F10/F9 内置输入法"
             "中/英切换（AIRY_IME_KEY=f9/f10/both 可配置）\n");
    return 0;
}

int cmd_task(const char *arg, void *ctx)
{
    (void)arg;
    (void)ctx;
    cli_outf("  %s/task <目标>%s 以显式任务模式执行；仅输入 %s/tasks%s 查看调度状态。\n",
             cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    return 0;
}

int cmd_clear(const char *arg, void *ctx)
{
    (void)arg;
    (void)ctx;
    cli_history_clear();
#ifdef _WIN32
    system("cls");
#else
    cli_outf("\033[2J\033[H");
#endif
    /* Re-render the pinned blue-framed system header so the clear keeps the
     * fixed-header layout consistent (models unified with model.yaml). */
    char t2[128], t1f[128], t1p[128];
    cli_think_cfg_load(t2, sizeof(t2), t1f, sizeof(t1f), t1p, sizeof(t1p));
    cli_print_system_header(t2[0] ? t2 : NULL, t1f[0] ? t1f : NULL,
                            t1p[0] ? t1p : NULL);
    return 0;
}

/* 0.1.21 任务状态单一事实源：task.submit 的终态/进度由 agent_d 写入工作
 * 大厅事件账本（hall.board 读面），sched.dag_list 只反映显式 DAG 调度。
 * /status 先看大厅账本；账本为空（无 agent 任务）时回退 sched 查询，避免
 * 任务刚跑完却显示「调度器空闲」的状态分裂。 */
static int status_print_hall(void)
{
    cJSON *res = NULL;
    if (cli_gw_json("hall.board", NULL, 4000, &res) != 0 || !res)
        return 0;
    cJSON *root = cli_json_unwrap(res);
    const cJSON *entries = cJSON_GetObjectItem(root, "entries");
    int n = cJSON_IsArray(entries) ? cJSON_GetArraySize(entries) : 0;
    if (n <= 0) {
        cJSON_Delete(root);
        return 0;
    }
    if (g_cli_print_mode) {
        cli_outf("hall tasks=%d\n", n);
    } else {
        char line[160];
        snprintf(line, sizeof(line), "工作大厅账本 · %d 个任务", n);
        cli_print_status("Super Agent:status", line);
    }
    for (int i = 0; i < n; i++) {
        const cJSON *e = cJSON_GetArrayItem(entries, i);
        const cJSON *id = cJSON_GetObjectItem(e, "execution_id");
        const cJSON *st = cJSON_GetObjectItem(e, "state");
        const cJSON *pg = cJSON_GetObjectItem(e, "progress");
        const char *sid = cJSON_IsString(id) ? id->valuestring : "?";
        const char *sst = cJSON_IsString(st) ? st->valuestring : "?";
        double prog = cJSON_IsNumber(pg) ? pg->valuedouble : 0.0;
        if (g_cli_print_mode) {
            cli_outf("  %s %s %.0f%%\n", sid, sst, prog * 100.0);
        } else {
            char hdr[96], txt[64];
            snprintf(hdr, sizeof(hdr), "hall:%s", sid);
            snprintf(txt, sizeof(txt), "%s %.0f%%", cli_state_cn(sst),
                     prog * 100.0);
            cli_print_status(hdr, txt);
        }
    }
    cJSON_Delete(root);
    return 1;
}

int cmd_status(const char *arg, void *ctx)
{
    (void)arg;
    (void)ctx;
    if (status_print_hall())
        return 0;
    cli_dag_item_t items[32];
    size_t count = 0;
    airy_err_t err = cli_dag_list_remote(items, 32, &count);
    if (err != AIRY_EOK) {
        char line[128];
        snprintf(line, sizeof(line), "任务列表查询失败：%s", cli_err_desc((int)err));
        cli_print_line("Super Agent:状态", line);
        return 0;
    }

    if (count == 0) {
        if (g_cli_print_mode) {
            cli_outf("sched idle\n");
        } else {
            cli_print_status("Super Agent:status",
                             "调度器空闲，无活动任务");
        }
        return 0;
    }

    char line[160];
    snprintf(line, sizeof(line), "sched_d · %zu 个任务", count);
    if (g_cli_print_mode) {
        cli_outf("sched dags=%zu\n", count);
    } else {
        cli_print_status("Super Agent:status", line);
    }
    for (size_t i = 0; i < count; i++) {
        cli_dag_item_t *it = &items[i];
        double prog = (it->node_count > 0)
                          ? ((double)it->done / (double)it->node_count)
                          : 0.0;
        if (g_cli_print_mode) {
            cli_outf("  %s %s %.0f%%\n", it->dag_id, it->status, prog * 100.0);
        } else {
            char hdr[96], txt[64];
            snprintf(hdr, sizeof(hdr), "sched_d:%s", it->dag_id);
            snprintf(txt, sizeof(txt), "%s %.0f%%", cli_state_cn(it->status),
                     prog * 100.0);
            cli_print_status(hdr, txt);
        }
    }
    return 0;
}

int cmd_quit(const char *arg, void *ctx)
{
    (void)arg;
    cli_cmd_ctx_t *c = (cli_cmd_ctx_t *)ctx;
    if (c && c->quit)
        *c->quit = 1;
    return 0;
}

/* 0.1.17 R5-G6：/tui 切换到全屏 TUI 渲染层。只置请求标志；主循环随后
 * fork agentrt-tui 子进程（唯一实现 cli_run_tui_frontend），TUI 退出后
 * 回到行式对话（exec 替换形态已退役）。 */
int cmd_tui(const char *arg, void *ctx)
{
    (void)arg;
    if (g_cli_print_mode) {
        cli_outf("  -p 模式无界面，/tui 不可用。\n");
        return 0;
    }
    cli_cmd_ctx_t *c = (cli_cmd_ctx_t *)ctx;
    if (c && c->switch_tui)
        *c->switch_tui = 1;
    return 0;
}
