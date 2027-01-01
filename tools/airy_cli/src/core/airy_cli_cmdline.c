// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file airy_cli_cmdline.c
 * @brief CLI 命令面：命令注册表 / 分发 / 用法 / 参数解析（域拆分自 main.c，2026-08-27）。
 *
 * CLI_COMMANDS 表（Tab 补全 SSoT，cli_internal.h 声明 extern）、
 * cli_commands_count、/xxx 命令分发（cli_dispatch_command）、-p/--json/-h
 * 参数解析（cli_parse_args）与用法输出。全局运行态见 main.c
 * （g_cli_print_mode / g_cli_json_mode 由本文件读写）。
 */

#include "cli_internal.h"
#include "cli_exit.h"
#include "cli_timeout.h"
#include "compat.h"

#include <stdio.h>
#include <string.h>

const cli_command_t CLI_COMMANDS[] = {
    {"/help", "显示所有命令", "/help [命令]", CLI_CAT_SESSION, 0, cmd_help},
    {"/clear", "清屏并清空对话上下文", "/clear", CLI_CAT_SESSION, 0, cmd_clear},
    {"/status", "查看调度器任务状态", "/status", CLI_CAT_SYSTEM, 0, cmd_status},
    {"/chain", "决策链可视化：/chain [task_id]（默认列出最近任务）", "/chain [task_id]", CLI_CAT_SYSTEM, 0, cmd_chain},
    {"/hall", "事件流：/hall（统计）/hall audit（审计完整性）/hall replay [n]（全局回放）", "/hall [audit | replay [n]]", CLI_CAT_SYSTEM, 0, cmd_hall},
    {"/orch", "流程编排：/orch <task>（七阶段管线：分解→规划→生成→批判→验证→审计→对齐）", "/orch <task>", CLI_CAT_SYSTEM, 1, cmd_orch},
    {"/quit", "退出 agentrt", "/quit", CLI_CAT_SESSION, 0, cmd_quit},
    {"/tui", "切换到全屏 TUI 渲染层（退出后返回行式对话）", "/tui", CLI_CAT_SESSION, 0, cmd_tui},
    {"/daemons", "查看全部 daemon 在线状态", "/daemons", CLI_CAT_SYSTEM, 0, cmd_daemons},
    {"/daemon", "管理 daemon：/daemon start|stop|restart|status [ns...]（默认全部）", "/daemon [start|stop|restart|status] [ns...]", CLI_CAT_SYSTEM, 0, cmd_daemon},
    {"/rpc", "直接调用 daemon 方法：/rpc <ns>.<method> [json]（ns 或 ns_d 均可）", "/rpc <ns>.<method> [json]", CLI_CAT_SYSTEM, 1, cmd_rpc},
    {"/stats", "查看 daemon 统计：/stats [ns]", "/stats [ns]", CLI_CAT_SYSTEM, 0, cmd_stats},
    {"/agents", "列出已注册智能体", "/agents", CLI_CAT_RESOURCE, 0, cmd_agents},
    {"/tools", "列出可用工具", "/tools", CLI_CAT_RESOURCE, 0, cmd_tools},
    {"/hooks", "列出事件钩子", "/hooks", CLI_CAT_RESOURCE, 0, cmd_hooks},
    {"/plugins", "列出插件", "/plugins", CLI_CAT_RESOURCE, 0, cmd_plugins},
    {"/channels", "列出消息通道", "/channels", CLI_CAT_RESOURCE, 0, cmd_channels},
    {"/market", "搜索市场（/market skill 搜技能）", "/market [skill] [query]", CLI_CAT_RESOURCE, 0, cmd_market},
    {"/models", "列出 LLM 模型", "/models", CLI_CAT_RESOURCE, 0, cmd_models},
    {"/apikey", "配置模型 API Key：/apikey list | set <N> <key>（N=model.yaml 行号）", "/apikey list | set <N> <key>", CLI_CAT_SECURITY, 0, cmd_apikey},
    {"/mem", "记忆链：/mem（最近记忆） /mem <query>（检索） /mem get <id>（详情）", "/mem [query | get <id>]", CLI_CAT_RESOURCE, 0, cmd_mem},
    {"/a2a", "发现 A2A 智能体", "/a2a", CLI_CAT_RESOURCE, 0, cmd_a2a},
    {"/metrics", "查询观测指标", "/metrics", CLI_CAT_SYSTEM, 0, cmd_metrics},
    {"/alerts", "查看监控告警", "/alerts", CLI_CAT_SYSTEM, 0, cmd_alerts},
    {"/tasks", "调度状态", "/tasks", CLI_CAT_SYSTEM, 0, cmd_tasks},
    {"/task", "显式任务模式：/task <目标> 进入 GCCP 任务执行", "/task <目标>", CLI_CAT_SYSTEM, 0, cmd_task},
    {"/info", "系统信息", "/info", CLI_CAT_SYSTEM, 0, cmd_info},
    {"/notify", "发布通知：/notify <topic> <msg>", "/notify <topic> <msg>", CLI_CAT_SECURITY, 1, cmd_notify},
    {"/vault", "凭据保险库：/vault list", "/vault list", CLI_CAT_SECURITY, 1, cmd_vault},
    {"/perm", "权限裁决：/perm <agent> <action> <resource>", "/perm <agent> <action> <resource>", CLI_CAT_SECURITY, 1, cmd_perm},
    {"/sanitize", "输入净化：/sanitize <input>", "/sanitize <input>", CLI_CAT_SESSION, 1, cmd_sanitize},
    {"/security", "安全状态（网络规则统计）", "/security", CLI_CAT_SECURITY, 0, cmd_security},
    {"/pending", "待审批工具调用（只读视图）", "/pending", CLI_CAT_SECURITY, 0, cmd_pending},
    {"/approve", "回传审批决议：/approve <request_id> allow|always|deny", "/approve <request_id> allow|always|deny", CLI_CAT_SECURITY, 1, cmd_approve},
    {"/jobs", "作业历史：/jobs [n]（列表） /jobs show <job_id>（审计留痕）", "/jobs [n] | show <job_id>", CLI_CAT_SECURITY, 0, cmd_jobs},
};

#define CLI_COMMANDS_COUNT (sizeof(CLI_COMMANDS) / sizeof(CLI_COMMANDS[0]))

size_t cli_commands_count(void)
{
    return CLI_COMMANDS_COUNT;
}

/* ---- 命令词匹配 helpers（社区反馈②）----
 * 此前分发对前缀回退的判定写反了比较长度：任何单字符输入（如 "/t"）
 * 以首字节 '/' 与首条命令恒等而误触 /help，"/tu" 这类短一字符输入则
 * 直触 /tui——用户输入被静默改道。现收敛为三步：精确命中优先；
 * 前缀缩写仅在唯一命中时放行；多义并列候选交用户裁决。 */

const cli_command_t *cli_cmd_exact(const char *tok)
{
    for (size_t i = 0; i < CLI_COMMANDS_COUNT; i++)
        if (strcmp(CLI_COMMANDS[i].name, tok) == 0)
            return &CLI_COMMANDS[i];
    return NULL;
}

/* tok 的前缀候选数；唯一命中时经 *out 带回表项。 */
int cli_cmd_prefix(const char *tok, const cli_command_t **out)
{
    size_t len = strlen(tok);
    int hits = 0;
    for (size_t i = 0; i < CLI_COMMANDS_COUNT; i++) {
        if (strncmp(CLI_COMMANDS[i].name, tok, len) == 0) {
            hits++;
            if (hits == 1 && out)
                *out = &CLI_COMMANDS[i];
        }
    }
    return hits;
}

void cli_cmd_list(const char *tok)
{
    size_t len = strlen(tok);
    cli_outf("  %s%s%s 有歧义，可匹配：", cli_c(CLR_YELLOW), tok, cli_c(CLR_RESET));
    for (size_t i = 0; i < CLI_COMMANDS_COUNT; i++)
        if (strncmp(CLI_COMMANDS[i].name, tok, len) == 0)
            cli_outf(" %s", CLI_COMMANDS[i].name);
    cli_outf("\n");
}

void cli_cmd_token(const char *input, char *tok, size_t cap)
{
    const char *sp = strchr(input, ' ');
    size_t n = sp ? (size_t)(sp - input) : strlen(input);
    snprintf(tok, cap, "%.*s", (int)n, input);
}

/**
 * @brief Slash-command dispatch: match /name; return 0 to fall through on miss
 */
int cli_dispatch_command(const char *input, void *ctx)
{
    if (input[0] != '/')
        return 0;

    char tok[CLI_CMD_TOK_MAX];
    cli_cmd_token(input, tok, sizeof(tok));

    const cli_command_t *cmd = cli_cmd_exact(tok);
    if (!cmd) {
        int hits = cli_cmd_prefix(tok, &cmd);
        if (hits > 1) {
            cli_cmd_list(tok);
            return 1;
        }
        if (hits == 0) {
            cli_outf("  %s未知命令%s %s，输入 %s/help%s 查看可用命令。\n",
                   cli_c(CLR_YELLOW), cli_c(CLR_RESET), input, cli_c(CLR_CYAN),
                   cli_c(CLR_RESET));
            return 1;
        }
    }

    const char *rest = input + strlen(tok);
    const char *arg = (*rest == ' ') ? rest + 1 : NULL;
    if (cmd->needs_args && (!arg || arg[0] == '\0')) {
        cli_outf("  %s%s%s 需要参数。%s\n", cli_c(CLR_YELLOW), cmd->name,
               cli_c(CLR_RESET), cmd->desc);
        cli_outf("  用法：%s\n", cmd->usage);
        return 1;
    }
    cmd->fn(arg, ctx);
    return 1;
}

/* 0.1.21 A-6：JSON 字符串转义（Windows 路径含反斜杠，双引号亦须转义）。 */
void cli_json_esc(char *dst, size_t cap, const char *src)
{
    size_t n = 0;

    for (; src && *src && n + 7 < cap; src++) {
        unsigned char c = (unsigned char)*src;

        if (c == '"' || c == '\\') {
            dst[n++] = '\\';
            dst[n++] = (char)c;
        } else if (c < 0x20) {
            n += (size_t)snprintf(dst + n, cap - n, "\\u%04x", c);
        } else {
            dst[n++] = (char)c;
        }
    }
    dst[n] = '\0';
}

/* 0.1.21 A-6：路径自证子命令。doctor、安装器与门禁同取此源（机制侧
 * airy_paths_query），禁止各自拼 $AIRY_HOME/... 造成双根分叉；单行 JSON
 * 便于 POSIX shell 用 sed 取字段（容器内未必有 python/jq）。 */
static int cli_cmd_paths(int argc, char *argv[])
{
    static const char *const keys[] = {
        "home", "bin", "lib", "run", "log",
        "config", "data", "tmp", "cache", "workspace",
    };
    airy_paths_view_t v;
    const char *vals[10];
    char esc[AIRY_PATH_MAX * 2];
    int json = g_cli_json_mode;

    for (int i = 0; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            json = 1;
            continue;
        }
        cli_outf("airy_cli: paths 不认识参数 %s\n", argv[i]);
        return 2;
    }
    if (airy_paths_query(&v) != AIRY_SUCCESS) {
        cli_outf("airy_cli: 路径解析失败\n");
        return 2;
    }
    vals[0] = v.home;
    vals[1] = v.bin;
    vals[2] = v.lib;
    vals[3] = v.run;
    vals[4] = v.log;
    vals[5] = v.config;
    vals[6] = v.data;
    vals[7] = v.tmp;
    vals[8] = v.cache;
    vals[9] = v.workspace;
    if (!json) {
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++)
            cli_outf("%s=%s\n", keys[i], vals[i]);
        return 0;
    }
    cli_outf("{\"schema\":1");
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        cli_json_esc(esc, sizeof(esc), vals[i]);
        cli_outf(",\"%s\":\"%s\"", keys[i], esc);
    }
    cli_outf("}\n");
    return 0;
}

static void cli_print_usage(void)
{
    cli_outf("用法: airy_cli [选项]\n");
    cli_outf("  %s-p%s, %s--print%s [PROMPT]  服务器单轮模式：执行一条指令后退出\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("                           （无 banner/提示符；省略 PROMPT 时从 stdin 读取）\n");
    cli_outf("  %s--json%s                 结构化 JSON 输出（与 %s-p%s 组合使用）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--gccp-answers%s <json>  %s-p%s 任务模式非交互提交 GCCP 四槽答案\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--success-criteria%s <json>  %s-p%s 任务模式非交互提交成功判据\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--verbose%s              失败时附原始错误 data（默认仅一行归因）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--allow-dangerous%s      显式放行高危工具审批（D-9，审计留痕）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--timeout%s <秒>          覆盖客户端等待上限（1..86400，四档统一，"
             "仍受服务端下限钳制）\n", cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--tui%s                  全屏 TUI 渲染层（agentrt-tui 子进程，退出码回传）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--legacy-tui%s           行式前端（默认交互宿主为 TUI，本项用于无 TUI 环境）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--events%s ndjson        事件流出口：stdout 只出 NDJSON 帧（可配 -p，管道多轮）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--quiet%s                事件模式下静音人类可读输出\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s--continue%s, %s--resume%s   恢复上次会话上下文（读 mem_d 最近记忆装配视图）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s-V%s, %s--version%s          输出版本号（构建期 VERSION SSoT 注入）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %s-h%s, %s--help%s             显示本帮助\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %spaths%s [--json]          路径体系快照（自检/门禁与安装器同一来源）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %smodels%s [--json] [--file F]  模型连接表快照（mode/端点/key 是否存在）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %smodel%s list|use <name>|remove <name> [--yes] [--force]  "
             "本地模型注册表\n", cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %smodel slot%s [get|set <t2|t1f|t1p> <model_id>]  三角色槽位视图/热切换\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %skey%s [--list] [--model M|--index N] [--key K] [--dry-run]  "
             "密钥装配引导（写入后立即连通验证）\n", cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %sgpu%s [--json]             加速器能力快照（驱动/版本/后端/降级原因）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %sbreakers%s [--json]        熔断读数（未闭合/总数/累计跳闸）\n",
           cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("  %sstatus%s [--json]          安装完整性快照（bin 绝对路径/版本/"
             "实测 sha256，缺件退出非 0）\n", cli_c(CLR_CYAN), cli_c(CLR_RESET));
    cli_outf("交互模式：直接运行 airy_cli 进入全屏 TUI；--legacy-tui 使用行式前端。"
             "输入 /help 查看命令。\n");
    {
        static const int codes[] = {
#define CLI_EXIT_CODE(name, value, text) value,
            CLI_EXIT_TABLE(CLI_EXIT_CODE)
#undef CLI_EXIT_CODE
        };
        size_t off = 0;
        char doc[160];

        off += (size_t)snprintf(doc, sizeof(doc), "退出码：");
        for (size_t i = 0; i < sizeof(codes) / sizeof(codes[0]); i++)
            off += (size_t)snprintf(doc + off, sizeof(doc) - off, "%s%d %s",
                                    i ? "；" : "", codes[i],
                                    cli_exit_doc((unsigned)codes[i]));
        (void)snprintf(doc + off, sizeof(doc) - off, "；126 TUI 不可用。\n");
        cli_outf("%s", doc);
    }
}

/* 开关型与自证型选项表（0.1.21 R18：左右分治，解析主循环只做查表）。
 * flag 非空即置位开关；action 1=输出版本后正常终止，2=输出用法后终止。 */
typedef struct {
    const char *name;
    int *flag;
    int action;
} cli_opt_t;

static const cli_opt_t k_cli_opts[] = {
    { "-p", &g_cli_print_mode, 0 },   { "--print", &g_cli_print_mode, 0 },
    { "--json", &g_cli_json_mode, 0 }, { "--verbose", &g_cli_verbose, 0 },
    { "--tui", &g_cli_tui_mode, 0 },  { "--quiet", &g_cli_quiet, 0 },
    { "--legacy-tui", &g_cli_legacy_tui, 0 },
    { "--continue", &g_cli_resume_mode, 0 },
    { "--resume", &g_cli_resume_mode, 0 },
    { "--allow-dangerous", &g_cli_allow_dangerous, 0 },
    /* 版本自证取运行期身份（airy_build_id）：与 /health、启动横幅同一来源。 */
    { "-V", NULL, 1 },                { "--version", NULL, 1 },
    { "-h", NULL, 2 },                { "--help", NULL, 2 },
};

/* 返回 0=未命中；1=已消费；2=已终止（版本/帮助）。 */
static int cli_opt_apply(const char *a)
{
    size_t i;
    for (i = 0; i < sizeof(k_cli_opts) / sizeof(k_cli_opts[0]); i++) {
        if (strcmp(a, k_cli_opts[i].name) != 0)
            continue;
        if (k_cli_opts[i].flag) {
            *k_cli_opts[i].flag = 1;
            return 1;
        }
        if (k_cli_opts[i].action == 1)
            cli_outf("airy_cli %s\n", airy_build_id());
        else
            cli_print_usage();
        return 2;
    }
    return 0;
}

/* 任务模式非交互 JSON 入参（--gccp-answers 对象 / --success-criteria 数组
 * 或对象）：形状不合法按用法错误拒绝，不做文本兜底。返回 0=未命中、
 * 1=已消费、2=用法错误。 */
static int cli_json_opt(int argc, char *argv[], int *ip)
{
    const char *a = argv[*ip];
    const char *v = (*ip + 1 < argc) ? argv[*ip + 1] : "";

    if (strcmp(a, "--gccp-answers") == 0) {
        if (v[0] != '{' || v[1] == '\0') {
            cli_outf("airy_cli: --gccp-answers 需要 JSON 对象字符串\n");
            cli_print_usage();
            return 2;
        }
        g_cli_gccp_answers = v;
    } else if (strcmp(a, "--success-criteria") == 0) {
        if ((v[0] != '[' && v[0] != '{') || v[1] == '\0') {
            cli_outf("airy_cli: --success-criteria 需要 JSON 数组或对象字符串\n");
            cli_print_usage();
            return 2;
        }
        g_cli_success_criteria = v;
    } else {
        return 0;
    }
    (*ip)++;
    return 1;
}

/* 带值选项：--timeout <秒>（D-8 四档统一覆盖）、--events ndjson（D-15
 * stdout 只出 NDJSON 帧，其它取值按用法错误拒绝，避免隐式降级）。
 * 返回 0=未命中；1=已消费；2=用法错误。 */
static int cli_vopt_apply(int argc, char *argv[], int *ip)
{
    const char *a = argv[*ip];
    int jr = cli_json_opt(argc, argv, ip);
    if (jr != 0)
        return jr;
    if (strcmp(a, "--timeout") == 0) {
        int ms = (*ip + 1 < argc) ? cli_tmo_parse_sec(argv[*ip + 1]) : -1;
        if (ms < 0) {
            cli_outf("airy_cli: --timeout 需要 1..86400 的秒数\n");
            cli_print_usage();
            return 2;
        }
        cli_tmo_set(ms);
        (*ip)++;
        return 1;
    }
    if (strcmp(a, "--events") == 0) {
        if (*ip + 1 >= argc || strcmp(argv[*ip + 1], "ndjson") != 0) {
            cli_outf("airy_cli: --events 仅支持 ndjson\n");
            cli_print_usage();
            return 2;
        }
        g_cli_events_mode = 1;
        (*ip)++;
        return 1;
    }
    return 0;
}

/* 子命令表：仅在单轮/事件模式下不可用（这两模式的首个非选项 token 是
 * prompt）。返回 0=未命中；1=已输出并正常终止；2=子命令自身失败。 */
typedef struct {
    const char *name;
    int (*run)(int, char **);
} cli_subcmd_t;

static const cli_subcmd_t k_cli_subcmds[] = {
    { "paths", cli_cmd_paths }, { "models", cli_cmd_models },
    { "model", cli_cmd_model }, { "key", cli_cmd_key },
    { "gpu", cli_cmd_gpu }, { "breakers", cli_cmd_breakers },
    { "status", cli_cmd_status },
};

static int cli_cmd_apply(const char *a, int ac, char **av)
{
    size_t i;
    if (g_cli_print_mode || g_cli_events_mode)
        return 0;
    for (i = 0; i < sizeof(k_cli_subcmds) / sizeof(k_cli_subcmds[0]); i++) {
        if (strcmp(a, k_cli_subcmds[i].name) != 0)
            continue;
        return k_cli_subcmds[i].run(ac, av) == 0 ? 1 : 2;
    }
    return 0;
}

/* 非选项 token：单轮/事件模式下作为 prompt（只接受一个）。返回 0=消费；
 * 2=用法错误。 */
static int cli_pos_apply(const char *a, const char **prompt)
{
    if (a[0] == '-') {
        cli_outf("airy_cli: 未知选项 %s%s%s\n", cli_c(CLR_YELLOW), a,
                 cli_c(CLR_RESET));
        cli_print_usage();
        return 2;
    }
    if (!g_cli_print_mode && !g_cli_events_mode) {
        cli_outf("airy_cli: 未知参数 %s%s%s（非选项参数仅可用于 %s-p%s 模式）\n",
                 cli_c(CLR_YELLOW), a, cli_c(CLR_RESET), cli_c(CLR_CYAN),
                 cli_c(CLR_RESET));
        cli_print_usage();
        return 2;
    }
    if (*prompt) {
        cli_outf("airy_cli: 多出的参数 %s%s%s（单轮模式只接受一个 prompt）\n",
                 cli_c(CLR_YELLOW), a, cli_c(CLR_RESET));
        cli_print_usage();
        return 2;
    }
    *prompt = a;
    return 0;
}

/* 模式互斥：--tui 与 -p 互斥；--events 独占 stdout，与 --tui/--json 冲突。 */
static int cli_mode_check(void)
{
    if (g_cli_tui_mode && g_cli_print_mode) {
        cli_outf("airy_cli: %s--tui%s 与 %s-p%s 互斥（全屏渲染层 vs 无界面单轮）\n",
                 cli_c(CLR_YELLOW), cli_c(CLR_RESET), cli_c(CLR_CYAN),
                 cli_c(CLR_RESET));
        return 2;
    }
    if (g_cli_events_mode && (g_cli_tui_mode || g_cli_json_mode)) {
        cli_outf("airy_cli: %s--events%s 与 %s--tui/--json%s 互斥（stdout 归属冲突）\n",
                 cli_c(CLR_YELLOW), cli_c(CLR_RESET), cli_c(CLR_CYAN),
                 cli_c(CLR_RESET));
        return 2;
    }
    if (g_cli_legacy_tui && g_cli_print_mode) {
        cli_outf("airy_cli: %s--legacy-tui%s 与 %s-p%s 互斥（行式前端 vs 无界面单轮）\n",
                 cli_c(CLR_YELLOW), cli_c(CLR_RESET), cli_c(CLR_CYAN),
                 cli_c(CLR_RESET));
        return 2;
    }
    if (g_cli_gccp_answers && !g_cli_print_mode) {
        cli_outf("airy_cli: %s--gccp-answers%s 仅可用于 %s-p%s 任务模式\n",
                 cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN),
                 cli_c(CLR_RESET));
        cli_print_usage();
        return 2;
    }
    if (g_cli_success_criteria && !g_cli_print_mode) {
        cli_outf("airy_cli: %s--success-criteria%s 仅可用于 %s-p%s 任务模式\n",
                 cli_c(CLR_CYAN), cli_c(CLR_RESET), cli_c(CLR_CYAN),
                 cli_c(CLR_RESET));
        cli_print_usage();
        return 2;
    }
    return 0;
}

/* 命令行解析（2026-08-21 自 main 抽离降圈复杂度）：支持选项与
 * -p 模式 prompt 任意顺序（`-p --json "prompt"`、`--json -p "prompt"`、
 * `-p "prompt" --json` 均合法），首个非选项 token 作为 prompt（含空格的
 * prompt 须用引号包裹）。返回 0=继续启动；1=已输出版本/帮助（正常终止，
 * 调用方以 0 退出）；2=参数错误（调用方以非 0 退出）。 */
int cli_parse_args(int argc, char *argv[], const char **out_print_prompt)
{
    for (int i = 1; i < argc; i++) {
        int rc = cli_opt_apply(argv[i]);
        if (rc == 2)
            return 1;
        if (rc == 1)
            continue;
        /* 带值选项：1=已消费本轮（含值的 i 已前移），2=用法错误。
         * 旧实现把「已消费」也当终止返回，--events/--timeout 一出现即
         * 静默退出（rc=0、零输出）。 */
        rc = cli_vopt_apply(argc, argv, &i);
        if (rc == 2)
            return 2;
        if (rc == 1)
            continue;
        rc = cli_cmd_apply(argv[i], argc - i - 1, argv + i + 1);
        if (rc != 0)
            return rc;
        rc = cli_pos_apply(argv[i], out_print_prompt);
        if (rc != 0)
            return rc;
    }
    return cli_mode_check();
}
