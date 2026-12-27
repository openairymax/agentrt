// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file airy_cli_taskflow.c
 * @brief 统一回合入口（C-15）：CLI 的对话与任务一律提交 task.submit。
 *
 * 不再由 CLI 本地分流 chat/task，也不在入口做蓝图缓存短路：模式裁决、
 * GCCP 门禁、计划宣告、工具执行与记忆落账全部在 agent_d 内完成，CLI 只
 * 负责上下文装配、交互确认与结果渲染。交互式（tty 且非 -p/--json）在
 * 收到 needs_intent / needs_criteria 时向用户确认后重提；-p 单次模式不会
 * 自动确认，但可用 --gccp-answers 提交四槽答案、--success-criteria 提交
 * 成功判据完成非交互确认，否则本轮零工具调用并返回 1。
 */

#include "cli_internal.h"
#include "cli_gw.h"
#include "cli_gw_json.h"
#include "airy_cli_exec.h"
#include "airy_cli_boot.h"

#ifdef AIRY_HAS_CJSON
#include <cjson/cJSON.h>
#endif

#include <stdio.h>
#include <string.h>

/* 一次 task.submit 覆盖规划 + 执行；执行轮次由引擎预算约束，传输层给足
 * 余量，避免长任务被 CLI 侧先掐断。 */
#define CLI_TASK_SUBMIT_TIMEOUT_MS 600000

#ifdef AIRY_HAS_CJSON
/* 输出语言后处理（Phase 3）：失败保持原文，不得因润色环节丢失回复。 */
static void task_lang_post(cJSON *res)
{
    cJSON *resp = cJSON_GetObjectItem(res, "response");
    if (!cJSON_IsString(resp) || !resp->valuestring || !resp->valuestring[0])
        return;
    cJSON *p = cJSON_CreateObject();
    if (!p)
        return;
    cJSON_AddStringToObject(p, "text", resp->valuestring);
    char *pj = cJSON_PrintUnformatted(p);
    cJSON_Delete(p);
    if (!pj)
        return;
    char *result = NULL;
    int rc = cli_gw_call("think.lang_postprocess", pj, 6000, &result);
    AIRY_FREE(pj);
    if (rc != 0 || !result) {
        AIRY_FREE(result);
        return;
    }
    cJSON *root = cJSON_Parse(result);
    AIRY_FREE(result);
    const cJSON *txt = root ? cJSON_GetObjectItem(root, "text") : NULL;
    if (cJSON_IsString(txt) && txt->valuestring && txt->valuestring[0]) {
        cJSON *rep = cJSON_CreateString(txt->valuestring);
        if (rep)
            cJSON_ReplaceItemInObject(res, "response", rep);
    }
    cJSON_Delete(root);
}

/* 只读字符串字段（缺失/类型不符统一返回空串，渲染侧不必判 NULL）。 */
static const char *task_str(const cJSON *obj, const char *key)
{
    const cJSON *v = cJSON_GetObjectItem(obj, key);
    return (cJSON_IsString(v) && v->valuestring) ? v->valuestring : "";
}

/* needs_intent 渲染：模式裁决原因 + 缺失槽位（服务端唯一权威来源）。 */
static void task_print_intent(const cJSON *res)
{
    const char *msg = task_str(res, "message");
    const char *mode = task_str(res, "mode");
    const char *reason = task_str(res, "mode_reason");
    char line[512];

    cli_print_line("GCCP", msg[0] ? msg
                                  : "任务目标尚不完整，需补齐 goal/context/constraints/plan。");
    snprintf(line, sizeof(line), "模式：%s%s%s%s", mode[0] ? mode : "task",
             reason[0] ? "（" : "", reason[0] ? reason : "", reason[0] ? "）" : "");
    cli_print_line("GCCP", line);

    const cJSON *missing = cJSON_GetObjectItem(res, "gccp_missing");
    if (cJSON_IsArray(missing)) {
        size_t off = 0;
        line[0] = '\0';
        for (int i = 0; i < cJSON_GetArraySize(missing); i++) {
            const cJSON *m = cJSON_GetArrayItem(missing, i);
            if (!cJSON_IsString(m) || !m->valuestring)
                continue;
            int n = snprintf(line + off, sizeof(line) - off, "%s%s",
                             off ? ", " : "缺少：", m->valuestring);
            if (n < 0)
                break;
            off += (size_t)n;
            if (off >= sizeof(line))
                break;
        }
        if (off)
            cli_print_line("GCCP", line);
    }
}

/* 判据示例：服务端在 needs_criteria 里下发的可执行 criteria 数组。 */
static const cJSON *task_example_criteria(const cJSON *res)
{
    const cJSON *ex = cJSON_GetObjectItem(res, "example");
    const cJSON *cr = cJSON_IsObject(ex) ? cJSON_GetObjectItem(ex, "criteria") : NULL;
    return cJSON_IsArray(cr) ? cr : NULL;
}

/* needs_criteria 渲染：判据缺失说明与可照抄的 criteria 示例。 */
static void task_print_criteria(const cJSON *res)
{
    const char *msg = task_str(res, "message");
    const cJSON *cr = task_example_criteria(res);
    char line[512];

    cli_print_line("GCCP", msg[0] ? msg
                                  : "任务模式至少需要一条成功判据。");
    if (cr) {
        char *s = cJSON_PrintUnformatted(cr);
        if (s) {
            snprintf(line, sizeof(line), "成功判据示例：%s", s);
            cli_print_line("GCCP", line);
            AIRY_FREE(s);
        }
    }
}

/* 交互式确认：仅 tty 且非 -p/--json 才询问；EOF 视为拒绝。 */
static int task_confirm(const char *question)
{
    char line[64];

    cli_outf("%s [y/N] ", question);
    fflush(stdout);
    if (!fgets(line, sizeof(line), stdin))
        return 0;
    return line[0] == 'y' || line[0] == 'Y';
}

static int task_interactive(void)
{
    return cli_stdio_tty() != 0 && !g_cli_print_mode && !g_cli_json_mode;
}

/* 消息追加：空内容不落数组，保持服务端消息序列合法。 */
static void task_add_msg(cJSON *arr, const char *role, const char *content)
{
    if (!arr || !role || !role[0] || !content || !content[0])
        return;
    cJSON *o = cJSON_CreateObject();
    if (!o)
        return;
    cJSON_AddStringToObject(o, "role", role);
    cJSON_AddStringToObject(o, "content", content);
    cJSON_AddItemToArray(arr, o);
}

/* 上下文装配与 TUI 对齐：系统指令 + 语言 + 记忆注入 + 历史 + 本轮输入。
 * 服务端 run_seed 在 messages 非空时以 messages 为准，末条必须是本轮输入。 */
static cJSON *task_build_messages(const char *input)
{
    cJSON *arr = cJSON_CreateArray();
    char mem_sys[1024];

    if (!arr)
        return NULL;
    task_add_msg(arr, "system", cli_system_prompt_now());
    task_add_msg(arr, "system", g_cli_lang_sys_prompt);
    cli_chat_mem_inject_system(input, mem_sys, sizeof(mem_sys));
    task_add_msg(arr, "system", mem_sys);
    for (size_t i = 0; i < g_history_count && i < CLI_HISTORY_MAX_MSGS; i++)
        task_add_msg(arr, g_history_roles[i], g_history_contents[i]);
    task_add_msg(arr, "user", input);
    return arr;
}

/* 每次提交重建参数对象：确认/判据在重提时追加，messages 整体复制。 */
static cJSON *task_request(const char *input, const cJSON *messages, int confirmed,
                           const cJSON *criteria)
{
    cJSON *p = cJSON_CreateObject();

    if (!p)
        return NULL;
    cJSON_AddStringToObject(p, "goal", input ? input : "");
    cJSON_AddStringToObject(p, "prompt", input ? input : "");
    /* 缺省 auto 交给服务端裁决；仅用户显式 /task 时声明 task。 */
    cJSON_AddStringToObject(p, "mode", g_cli_task_mode ? "task" : "auto");
    if (g_cli_allow_dangerous)
        cJSON_AddBoolToObject(p, "allow_dangerous", 1);
    cJSON_AddStringToObject(p, "client", "cli");
    cJSON_AddStringToObject(p, "session_id", cli_session_conv());
    if (messages) {
        cJSON *copy = cJSON_Duplicate(messages, 1);
        if (copy)
            cJSON_AddItemToObject(p, "messages", copy);
    }
    if (confirmed)
        cJSON_AddBoolToObject(p, "gccp_confirmed", 1);
    if (g_cli_gccp_answers)
        cJSON_AddStringToObject(p, "gccp_answers", g_cli_gccp_answers);
    if (g_cli_success_criteria)
        cJSON_AddStringToObject(p, "success_criteria", g_cli_success_criteria);
    if (criteria) {
        cJSON *copy = cJSON_Duplicate(criteria, 1);
        if (copy)
            cJSON_AddItemToObject(p, "success_criteria", copy);
    }
    return p;
}

/* 结果自述成败：必须有显式成功状态，缺字段按失败处理（fail-closed）。 */
static int task_result_ok(const cJSON *res)
{
    const char *st = task_str(res, "status");

    if (st[0])
        return strcmp(st, "completed") == 0 || strcmp(st, "ok") == 0;
    return cJSON_IsTrue(cJSON_GetObjectItem(res, "success"));
}

/* 打印 task.submit 响应：--json 原样输出，-p 输出纯文本，否则带页头。 */
static void task_show_result(cJSON *res)
{
    const cJSON *resp = cJSON_GetObjectItem(res, "response");
    const char *text = (cJSON_IsString(resp) && resp->valuestring) ? resp->valuestring : "";

    if (g_cli_json_mode) {
        char *out = cJSON_PrintUnformatted(res);
        if (out) {
            cli_outf("%s\n", out);
            AIRY_FREE(out);
        }
    } else if (g_cli_print_mode) {
        if (text[0])
            cli_outf("%s\n", text);
    } else if (text[0]) {
        cli_print_line("Super Agent", text);
    } else {
        cli_print_line("Super Agent", "任务已完成（无文本输出）。");
    }
}

/* 门禁响应处理：1 = 已获确认可重提，-1 = 保持失败并收口，0 = 非门禁响应。 */
static int task_gate_step(const char *status, cJSON *res, int *confirmed, cJSON **criteria)
{
    if (strcmp(status, "needs_intent") == 0) {
        task_print_intent(res);
        if (!*confirmed && task_interactive() &&
            task_confirm("检测到任务模式，是否确认按上述目标执行？")) {
            *confirmed = 1;
            return 1;
        }
        return -1;
    }
    if (strcmp(status, "needs_criteria") == 0) {
        task_print_criteria(res);
        const cJSON *ex = task_example_criteria(res);
        if (ex && !*criteria && task_interactive() &&
            task_confirm("是否采用以上示例作为成功判据继续？")) {
            *criteria = cJSON_Duplicate(ex, 1);
            *confirmed = 1;
            if (*criteria)
                return 1;
        }
        return -1;
    }
    if (strcmp(status, "paused") == 0) {
        cli_print_status("Sub agent_d Agent",
                         "任务已暂停（预算/检查点），可通过 resume_token 继续");
        task_show_result(res);
        return -1;
    }
    return 0;
}

/* 单轮提交：失败已就地打印并按网关错误收口，返回 NULL。 */
static cJSON *task_submit(const char *input, const cJSON *messages,
                          int confirmed, const cJSON *criteria)
{
    cJSON *params = task_request(input, messages, confirmed, criteria);
    cJSON *res = NULL;
    char line[256];

    if (!params) {
        cli_print_line("Super Agent", "任务提交失败：内存不足");
        return NULL;
    }
    cli_print_status("Sub agent_d Agent", "task.submit（plan-execute）");
    if (cli_gw_json("task.submit", params, CLI_TASK_SUBMIT_TIMEOUT_MS, &res) != 0 || !res) {
        const char *err = cli_gw_err_take();
        snprintf(line, sizeof(line), "任务提交失败：%s",
                 (err && err[0]) ? err : "网关不可达或任务服务未就绪");
        cli_print_line("Super Agent", line);
        cJSON_Delete(res);
        return NULL;
    }
    return res;
}

/* 终态收口：打印任务状态与正文，落对话历史并回填本轮成败。 */
static void task_finish(cJSON *res, const char *input, int *failed)
{
    const char *status = task_str(res, "status");
    const char *task_id = task_str(res, "task_id");
    const char *mode = task_str(res, "mode");
    const char *reason = task_str(res, "mode_reason");
    const char *resp = task_str(res, "response");
    char line[256];

    task_lang_post(res);
    resp = task_str(res, "response");
    cli_trace("task", "id=%s mode=%s reason=%s status=%s", task_id, mode, reason, status);
    snprintf(line, sizeof(line), "task=%s mode=%s%s%s", task_id, mode,
             reason[0] ? " · " : "", reason[0] ? reason : "");
    cli_print_status("Sub agent_d Agent", line);
    /* C-17：unverified 表示内容可交付但判据未取证，与 TUI 同口径：
     * 保留对话历史，但本轮按未完成返回非 0，脚本不得当成功。 */
    int ok = task_result_ok(res);
    if (strcmp(status, "unverified") == 0)
        cli_print_status("Super Agent", "任务未验证：判据未完成取证，正文已交付。");
    task_show_result(res);
    if (resp[0] && (ok || strcmp(status, "unverified") == 0)) {
        cli_history_add("user", input, NULL);
        cli_history_add("assistant", resp, NULL);
    }
    *failed = ok ? 0 : 1;
}
#endif /* AIRY_HAS_CJSON */

/* 非交互判据形状校验：必须是合法 JSON 数组或 {"criteria":[...]} 对象，
 * 与 agent_d criteria_ok 的线形态一致；解析失败直接拒绝，不做文本兜底。 */
static int task_crit_valid(void)
{
    if (!g_cli_success_criteria)
        return 1;
    cJSON *root = cJSON_Parse(g_cli_success_criteria);
    int ok = root && (cJSON_IsArray(root) || cJSON_IsObject(root));
    if (root)
        cJSON_Delete(root);
    return ok;
}

int cli_run_task_pipeline(cli_runtime_ctx_t *rt, const char *input, uint64_t turn_start)
{
#ifdef AIRY_HAS_CJSON
    (void)rt;

    if (!task_crit_valid()) {
        cli_print_line("Super Agent",
                       "任务提交失败：--success-criteria 不是合法 JSON 数组或对象");
        cli_print_turn(cli_now_ms() - turn_start, NULL);
        return 1;
    }

    cJSON *messages = task_build_messages(input);
    cJSON *criteria = NULL;
    int confirmed = 0;
    int failed = 1;

    if (!messages) {
        cli_print_line("Super Agent", "任务提交失败：内存不足");
        cli_print_turn(cli_now_ms() - turn_start, NULL);
        return 1;
    }

    /* 最多三轮：初始提交 → 目标确认 → 示例判据确认；任一步拒绝即收口。 */
    for (int round = 0; round < 3; round++) {
        cJSON *res = task_submit(input, messages, confirmed, criteria);
        if (!res)
            break;
        int gate = task_gate_step(task_str(res, "status"), res, &confirmed, &criteria);
        if (gate > 0) {
            cJSON_Delete(res);
            continue;
        }
        if (gate < 0) {
            cJSON_Delete(res);
            break;
        }
        task_finish(res, input, &failed);
        cJSON_Delete(res);
        break;
    }

    if (criteria)
        cJSON_Delete(criteria);
    cJSON_Delete(messages);
    cli_print_turn(cli_now_ms() - turn_start, NULL);
    return failed;
#else
    (void)rt;
    (void)input;
    (void)turn_start;
    cli_print_line("Super Agent", "任务提交失败：当前构建未启用 cJSON");
    return 1;
#endif
}
