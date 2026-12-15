// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_chat_tool_view.c
 * @brief 聊天工具过程直印域：动作名映射、错误摘要与结果折叠上报。
 *
 * 0.1.21 G24：自 cli_chat_tools.c 拆出的展示面（0.1.19 自
 * airy_cli_output.c 迁入消费点）。执行编排在 cli_chat_tools.c，回合编排在
 * cli_chat_tool_round.c，跨件契约见 cli_chat_internal.h。
 */

#include "cli_internal.h"
#include "cli_chat_internal.h"

#include "cli_prelude.h"

#ifdef AIRY_HAS_CJSON
#include <cjson/cJSON.h>

/* ---- 工具过程直印 ----
 *
 * 0.1.21 D-11：工具可见性以真实注册目录为准，客户端不再用白名单猜测并
 * 隐藏未登记标识符。把未知工具藏起来会让「工具明明跑了、界面却空白」
 * 比显示内部标识符更难诊断，也让新增工具在旧客户端上完全不可见。与
 * TUI 侧 app/toolcat.rs::label 同源同语义：能映射出中文动作就用动作名，
 * 否则原样显示 tool_id。 */

static const char *cli_tool_action(const char *name)
{
    static const struct { const char *tool; const char *action; } map[] = {
        {"web_search", "搜索网络"}, {"web_fetch", "抓取网页"},
        {"fs_read", "读取文件"},   {"fs_write", "写入文件"},
        {"fs_list", "列出目录"},   {"fs_ls", "列出目录"},
        {"fs_info", "查看文件信息"}, {"fs_mkdir", "创建目录"},
        {"fs_rm", "删除文件"},     {"fs_glob", "匹配文件"},
        {"fs_grep", "搜索内容"},   {"fs_edit", "编辑文件"},
        {"fs_delete", "删除文件"}, {"shell_run", "执行命令"},
        {"git_exec", "执行 Git 命令"}, {"git_diff", "查看差异"},
        {"git_apply", "应用补丁"}, {"tool_create", "创建工具"},
        {"priv_exec", "特权执行"}, {"maths_eval", "数学计算"},
        {"maths_stats", "数学统计"}, {"maths_plot", "绘制图形"},
        {"agent.spawn", "派生智能体"}, {"agent.invoke", "调用智能体"},
        {"think.depth", "深度思考"}, {"memory.get", "读取记忆"},
        {"memory.put", "写入记忆"},
    };
    if (!name || !name[0])
        return "";
    for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++) {
        if (strcmp(name, map[i].tool) == 0)
            return map[i].action;
    }
    /* 未映射不等于未登记：原样上屏，只记长度以便发现新工具未配动作名。 */
    AIRY_LOG_WARN("airy_cli: 工具无动作名映射，按原始标识符显示 (len=%zu)", strlen(name));
    return name;
}

/* 剥去 "Web fetch failed (...): " 前缀，返回错误正文起点。 */
static const char *cli_tool_err_body(const char *raw)
{
    const char *p = raw;
    if (strncmp(p, "Web fetch failed", 16) != 0)
        return p;
    const char *close = strchr(p, ')');
    if (close && close[1] == ':') p = close + 2;
    while (*p == ' ') p++;
    return p;
}

/* 常见网络错误到中文摘要的映射；未命中返回 NULL。 */
static const char *cli_tool_err_map(const char *p)
{
    if (strstr(p, "timed out") || strstr(p, "Timeout") || strstr(p, "timeout"))
        return "连接超时";
    if (strstr(p, "refused") || strstr(p, "Failed to connect") || strstr(p, "couldn't connect"))
        return "连接被拒绝";
    if (strstr(p, "Could not resolve") || strstr(p, "getaddrinfo") || strstr(p, "resolve host"))
        return "无法解析域名";
    if (strstr(p, "404") || strstr(p, "Not Found"))
        return "页面不存在 (404)";
    return NULL;
}

/* 取首行：plain 直印单行语义。 */
static void cli_tool_err_line(const char *p, char *out, size_t cap)
{
    size_t o = 0;
    for (; p[o] && o + 1 < cap; o++) {
        if (p[o] == '\n' || p[o] == '\r') break;
        out[o] = p[o];
    }
    out[o] = '\0';
}

/* 失败摘要：常见网络错误映射为可读中文，其余取首行。 */
static void cli_tool_error_summary(const char *raw, char *out, size_t cap)
{
    if (!out || cap == 0) return;
    out[0] = '\0';
    if (!raw || !raw[0]) return;
    const char *p = cli_tool_err_body(raw);
    const char *mapped = cli_tool_err_map(p);
    if (mapped) {
        snprintf(out, cap, "%s", mapped);
        return;
    }
    cli_tool_err_line(p, out, cap);
}

/* 工具过程行：-p 走 stderr trace（stdout 留给最终答案，脚本可解析）；
 * 交互 plain 直印（无 icon 无色，0.1.19 体验面清退）。 */
void cli_print_tool(const char *name, const char *detail, int ok, int done)
{
    const char *action = cli_tool_action(name);
    char line[192];
    if (!done)
        snprintf(line, sizeof(line), "%s…", action);
    else if (ok || !detail || !detail[0])
        snprintf(line, sizeof(line), "%s%s", action, ok ? " 完成" : " 失败");
    else
        snprintf(line, sizeof(line), "%s — %s", action, detail);
    cli_trace("tool", "%s", line);
    if (!g_cli_print_mode)
        cli_print_line("Tool", line);
}

/* 从 JSON 对象取字符串字段；缺键或类型不符返回 NULL。 */
const char *cli_json_str(cJSON *o, const char *key)
{
    cJSON *it = o ? cJSON_GetObjectItem(o, key) : NULL;
    return (it && cJSON_IsString(it)) ? it->valuestring : NULL;
}

/* 结果折叠摘要：ok 取 output、失败取 error。树必须在直印之后释放
 * （UAF 修复 2026-08-16：detail 指向 cJSON 树内字符串）。 */
void cli_tool_report(const char *name, const char *json, int ok)
{
    char err_sum[128] = "";
    const char *detail = NULL;
#ifdef AIRY_HAS_CJSON
    cJSON *root = cJSON_Parse(json);
    if (root)
        detail = ok ? cli_json_str(root, "output") : cli_json_str(root, "error");
#else
    detail = ok ? NULL : json;
#endif
    if (!ok)
        cli_tool_error_summary(detail, err_sum, sizeof(err_sum));
    cli_print_tool(name, err_sum, ok, 1);
#ifdef AIRY_HAS_CJSON
    if (root)
        cJSON_Delete(root);
#endif
}

#endif /* AIRY_HAS_CJSON */
