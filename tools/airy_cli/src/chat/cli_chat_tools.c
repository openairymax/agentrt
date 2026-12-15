// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_chat_tools.c
 * @brief airy_cli chat tool-use loop sub-module: schema, message buffer and tool execution.
 *
 * 聊天工具回路（Claude Code / Codex tool-use 范式，2026-08-15）：
 * 日常对话同样可以调用工具——模型看到 web_search / web_fetch / fs_*
 * 定义，回答时可返回 tool_calls；CLI 执行工具、把结果以 role="tool"
 * 消息回填，再请求一轮，直到模型不再调用工具，最后流式渲染最终回复。
 *
 * 工具行为 SSoT 在 tool_d（builtin.c/builtin_net.c 真实实现，非桩），
 * CLI 只做协议编排：工具执行细节在 tool_d，对话策略在 CLI（机制/策略
 * 分离，Linux 哲学）。架构约束（2026-08-25）：工具执行统一经 gateway
 * 派发（tool.execute → gateway → SYS_SVC_CALL → tool_d，带 ACL
 * fail-closed），与 gateway agent.run 同一路径；不直连 tool.sock。
 *
 * 安全护栏：工具轮上限 CLI_CHAT_TOOL_MAX_ROUNDS（防模型无限工具循环）；
 * 工具结果按折叠摘要渲染到屏幕（全量文本仍回填模型上下文）。
 *
 * 0.1.21 G24：工具过程直印域拆至 cli_chat_tool_view.c，工具回合编排域拆至
 * cli_chat_tool_round.c；跨件契约收敛于 cli_chat_internal.h。
 */

#include "cli_internal.h"
#include "cli_chat_internal.h"

#include "cli_gw.h" /* 架构约束 2026-08-25：统一经 gateway 派发 */
#include "cli_timeout.h" /* 0.1.21 D-8：工具等待上限统一超时阶梯 */

#include "cli_prelude.h"
#include "err_class.h" /* 0.1.19 N1：工具失败按 class/code/diag 透传 */

#include "airy_tool_schema.h"

#ifdef AIRY_HAS_CJSON
#include <cjson/cJSON.h>

/* tool_result_t 定义于 daemons/tool_d/include/tool_service.h（CLI 已含该
 * include 路径）；web_search_tool / web_fetch_tool 声明于 tool_d/src/
 * tool_builtin_internal.h（src 目录不对外），已编译进 airy_tool_service
 * 库（builtin_net.c），此处 extern 声明直接链接调用。 */
#include "tool_service.h"

#ifdef _WIN32
/* Windows：builtin_net.c 的 web_search_tool 仅在 POSIX 编译（#ifndef
 * _WIN32），此处提供与 web_fetch_tool 平台降级一致的实现——真实报告平台
 * 能力边界（网络工具在 Windows 暂缺 curl 子进程实现），非桩函数。 */
int web_search_tool(const char *params_json, tool_result_t *res)
{
    (void)params_json;
    if (!res)
        return AIRY_ERR_INVALID_PARAM;
    res->error = AIRY_STRDUP("web_search is not supported on this platform");
    return AIRY_ERR_NOT_SUPPORTED;
}
#else
int web_search_tool(const char *params_json, tool_result_t *res);
#endif
int web_fetch_tool(const char *params_json, tool_result_t *res);

/* 聊天工具回路 schema：单一权威在 commons airy_tool_schema.h（逐工具片段
 * 宏，与 tool_d BTOOL 注册一一对应），此处按子集策略引用宏拼装，禁止手写
 * schema 文本。子集 = 16 − 4：shell_run / git_exec / git_diff / git_apply
 * 高危不入聊天回路（留给任务管线审批链）。
 * 本地文件读写 + 联网检索 + 数学外挂构成超级智能体的日常能力：
 * fs_read/fs_write/fs_list/fs_glob/fs_grep/fs_edit/fs_delete +
 * web_search/web_fetch + maths_eval/maths_stats/maths_plot。 */
const char *cli_chat_tools_json =
    "[" AIRY_TOOL_JSON_FS_READ "," AIRY_TOOL_JSON_FS_WRITE ","
    AIRY_TOOL_JSON_FS_LIST "," AIRY_TOOL_JSON_FS_GLOB ","
    AIRY_TOOL_JSON_FS_GREP "," AIRY_TOOL_JSON_FS_EDIT ","
    AIRY_TOOL_JSON_FS_DELETE "," AIRY_TOOL_JSON_WEB_SEARCH ","
    AIRY_TOOL_JSON_WEB_FETCH "," AIRY_TOOL_JSON_MATHS_EVAL ","
    AIRY_TOOL_JSON_MATHS_STATS "," AIRY_TOOL_JSON_MATHS_PLOT "]";

/* 动态消息缓冲：工具轮需要逐步追加 assistant tool_calls 与 role="tool"
 * 结果消息。content / tool_call_id / tool_calls_json 的副本由 owned 数组
 * 统一管理，msgbuf_free 时一并释放。（类型定义在 cli_internal.h，供
 * cli_chat.c 的 cli_chat_reply 直接声明栈上实例。） */
void cli_msgbuf_free(cli_chat_msgbuf_t *b)
{
    if (!b)
        return;
    for (size_t i = 0; i < b->owned_count; i++)
        AIRY_FREE(b->owned[i]);
    AIRY_FREE(b->owned);
    AIRY_FREE(b->msgs);
    AIRY_MEMSET(b, 0, sizeof(*b));
}

static const char *cli_msgbuf_own(cli_chat_msgbuf_t *b, const char *s)
{
    if (!s)
        return NULL;
    char *copy = AIRY_STRDUP(s);
    if (!copy)
        return NULL;
    if (b->owned_count >= b->owned_cap) {
        size_t new_cap = b->owned_cap ? b->owned_cap * 2 : 16;
        char **grown = (char **)AIRY_REALLOC(b->owned, new_cap * sizeof(char *));
        if (!grown) {
            AIRY_FREE(copy);
            return NULL;
        }
        b->owned = grown;
        b->owned_cap = new_cap;
    }
    b->owned[b->owned_count++] = copy;
    return copy;
}

void cli_msgbuf_push(cli_chat_msgbuf_t *b, const char *role, const char *content,
                     const char *tool_call_id, const char *tool_calls_json,
                     const char *reasoning_content)
{
    if (b->count >= b->cap) {
        size_t new_cap = b->cap ? b->cap * 2 : 16;
        llm_message_t *grown = (llm_message_t *)AIRY_REALLOC(b->msgs, new_cap * sizeof(llm_message_t));
        if (!grown)
            return;
        b->msgs = grown;
        b->cap = new_cap;
    }
    llm_message_t *m = &b->msgs[b->count++];
    m->role = role;
    m->content = cli_msgbuf_own(b, content);
    m->tool_call_id = cli_msgbuf_own(b, tool_call_id);
    m->tool_calls_json = cli_msgbuf_own(b, tool_calls_json);
    /* DeepSeek thinking mode requires the assistant turn's reasoning_content
     * to be echoed verbatim on tool-loop re-send (else HTTP 400). */
    m->reasoning_content = cli_msgbuf_own(b, reasoning_content);
}

/* 工具执行主体：CLI 聊天回路的默认身份（ACL permission_rules.yaml 的
 * coding_v1 标准工作集）。tool_d 的 execute RPC 按该主体做 fail-closed
 * 权限判定，未显式 allow 的工具一律拒绝。 */
#define CLI_TOOL_AGENT "coding_v1"

/* C-11/D-8：作业轮询参数。工具自身预算由 tool_d 按元数据/请求夹取（上限
 * 600s），客户端等待上限来自超时阶梯（tool.async ≥ client 层），避免同步
 * execute 被链路超时截断；单次 submit/poll 走 tool.sync 档。 */
#define CLI_TOOL_POLL_MS 200

/* 原地规范化绝对路径：空段与 "." 丢弃，".." 回退上一段，其余段保留。
 * dst 恒 ≤ 当前段起点，故边读边写不破坏未消费内容。 */
static void path_trim_dots(char *path)
{
    char *dst = path;
    const char *p = path;

    while (*p) {
        while (*p == '/')
            p++;
        const char *seg = p;
        while (*p && *p != '/')
            p++;
        size_t len = (size_t)(p - seg);

        if (len == 0)
            break;
        if (len == 1 && seg[0] == '.')
            continue;
        if (len == 2 && seg[0] == '.' && seg[1] == '.') {
            if (dst > path + 1) {
                dst -= 1;
                while (dst > path && dst[-1] != '/')
                    dst -= 1;
            }
            continue;
        }
        dst[0] = '/';
        AIRY_MEMCPY(dst + 1, seg, len);
        dst += 1 + len;
    }
    *dst = '\0';
}

/* 相对路径绝对化：tool_d 在 daemon 启动目录解析相对路径，与 CLI 的 cwd
 * 不一致（2026-08-16 实测：模型传 "test_edit.txt" 被 tool_d 按自己的 cwd
 * 解析失败）。CLI 是用户会话的语义边界——用户说"当前目录"就是 CLI 的
 * cwd，故将 fs 工具的路径参数基于 CLI cwd 转为绝对路径（并规范化
 * "." / ".." 段）。 */
static void cli_tool_absolutize_path(cJSON *args, const char *key)
{
    cJSON *v = cJSON_GetObjectItem(args, key);
    if (!v || !cJSON_IsString(v) || !v->valuestring || !v->valuestring[0])
        return;
    const char *p = v->valuestring;
    if (p[0] == '/')
        return;
#if !defined(_WIN32)
    char cwd[4096];
    if (!getcwd(cwd, sizeof(cwd)))
        return;
    size_t cl = strlen(cwd);
    size_t pl = strlen(p);
    if (cl + pl + 2 > sizeof(cwd))
        return;
    char out[4096];
    snprintf(out, sizeof(out), "%s/%s", cwd, p);
    path_trim_dots(out);
    if (out[0] == '\0')
        snprintf(out, sizeof(out), "%s/", cwd);
    cJSON_SetValuestring(v, out);
#else
    (void)p; /* Windows 平台：保持原样（daemon 与 CLI 同盘时语义一致） */
#endif
}

/* 统一工具失败载荷（0.1.19 N1 L2）：失败必须携带 err 三元组供上层按
 * class 分诊；用 cJSON 构造，避免原文含引号破坏 JSON（原 snprintf 拼接
 * 在网关文案带引号时会产出非法 JSON）。 */
static char *chat_tool_fail(airy_err_t code, const char *diag)
{
    cJSON *r = cJSON_CreateObject();
    if (!r)
        return AIRY_STRDUP("{\"ok\":false,\"error\":\"out of memory\"}");
    cJSON_AddBoolToObject(r, "ok", 0);
    cJSON_AddStringToObject(r, "error", diag);
    airy_err_json_put(r, airy_err_class_of(code), code, diag, NULL);
    char *s = cJSON_PrintUnformatted(r);
    cJSON_Delete(r);
    return s ? s : AIRY_STRDUP("{\"ok\":false,\"error\":\"out of memory\"}");
}

static char *chat_tool_deny(airy_err_t code, const char *diag, int *out_ok)
{
    if (out_ok)
        *out_ok = 0;
    return chat_tool_fail(code, diag);
}

/* fs 工具的路径参数按 CLI cwd 绝对化：fs_glob 取 base（模型常省略，缺省
 * 补 CLI cwd），其余 fs_* 取 path；非 fs 工具不动参数（key 缺失即 no-op）。 */
static void chat_fs_paths(const char *id, cJSON *pargs)
{
    if (strncmp(id, "fs_", 3) != 0)
        return;
    int glob = strcmp(id, "fs_glob") == 0;
    cli_tool_absolutize_path(pargs, glob ? "base" : "path");
    if (!glob || cJSON_GetObjectItem(pargs, "base"))
        return;
#if !defined(_WIN32)
    char cwd[4096];
    if (getcwd(cwd, sizeof(cwd)))
        cJSON_AddStringToObject(pargs, "base", cwd);
#endif
}

static char *chat_params(const char *id, const char *args_json, airy_err_t *perr)
{
    cJSON *pargs = cJSON_Parse(args_json);
    cJSON *params = pargs ? cJSON_CreateObject() : NULL;
    if (!pargs || !params) {
        /* 0.1.14 诊断增强：解析失败记录 cJSON 错误位置与参数前缀，
         * 定位上游（模型输出/流帧截断）问题。 */
        const char *epos = pargs ? NULL : cJSON_GetErrorPtr();
        if (epos)
            cli_trace("chat", "%s args parse fail len=%zu err@%d head=%.*s", CLI_ICON_CROSS,
                      strlen(args_json), (int)(epos - args_json),
                      (int)cli_utf8_safe_len(args_json, 100), args_json);
        *perr = pargs ? AIRY_ERR_OUT_OF_MEMORY : AIRY_ERR_INVALID_PARAM;
        cJSON_Delete(pargs);
        cJSON_Delete(params);
        return NULL;
    }
    cJSON_AddStringToObject(params, "tool_id", id);
    chat_fs_paths(id, pargs);
    cJSON_AddItemToObject(params, "params", pargs);
    cJSON_AddStringToObject(params, "agent_id", CLI_TOOL_AGENT);
    char *s = cJSON_PrintUnformatted(params);
    cJSON_Delete(params);
    if (!s)
        *perr = AIRY_ERR_OUT_OF_MEMORY;
    return s;
}

/* 提交作业：成功返回 0 并写出 job_id。失败（旧网关未放行 / 旧 tool_d
 * 无该方法）由调用方回退同步 execute，不改变既有行为。 */
static int chat_job_submit(const char *params_json, char *job_id, size_t cap)
{
    char *body = NULL;
    int ret = cli_gw_call("tool.submit", params_json, cli_tmo_ms(CLI_TMO_TOOL_SYNC),
                          &body);
    cJSON *root;
    const char *id;
    int ok;

    if (ret != 0 || !body) {
        AIRY_FREE(body);
        return ret != 0 ? ret : AIRY_ERR_PROTOCOL;
    }
    root = cJSON_Parse(body);
    id = cli_json_str(root, "job_id");
    ok = id && id[0] && strlen(id) + 1 <= cap;
    if (ok)
        snprintf(job_id, cap, "%s", id);
    cJSON_Delete(root);
    AIRY_FREE(body);
    return ok ? 0 : AIRY_ERR_PROTOCOL;
}

/* 轮询作业至终态：返回 tool_d 的终态 JSON（与 execute 的 result 同形）；
 * 仍运行则 sleep 后继续，超时/链路失败返回 NULL（此时作业可能仍在跑，
 * 但绝不能重放 execute，否则产生重复副作用）。 */
static char *chat_job_wait(const char *job_id)
{
    cJSON *q = cJSON_CreateObject();
    char *qj;
    char *body = NULL;
    long waited = 0;
    const int wait_ms = cli_tmo_ms(CLI_TMO_TOOL_ASYNC);

    if (!q)
        return NULL;
    cJSON_AddStringToObject(q, "job_id", job_id);
    qj = cJSON_PrintUnformatted(q);
    cJSON_Delete(q);
    if (!qj)
        return NULL;

    for (;;) {
        cJSON *root;
        const char *state;
        int running;

        AIRY_FREE(body);
        body = NULL;
        if (cli_gw_call("tool.poll", qj, cli_tmo_ms(CLI_TMO_TOOL_SYNC), &body) != 0 ||
            !body)
            break;
        root = cJSON_Parse(body);
        state = cli_json_str(root, "state");
        running = state && strcmp(state, "running") == 0;
        if (!running) {
            char *out = cJSON_PrintUnformatted(root);
            cJSON_Delete(root);
            AIRY_FREE(body);
            AIRY_FREE(qj);
            return out;
        }
        cJSON_Delete(root);
        if (waited >= wait_ms)
            break;
        airy_sleep_ms(CLI_TOOL_POLL_MS);
        waited += CLI_TOOL_POLL_MS;
    }
    AIRY_FREE(body);
    AIRY_FREE(qj);
    return NULL;
}

static void chat_fill(cJSON *r, cJSON *root, int ok)
{
    cJSON *out = cJSON_GetObjectItem(root, "output");
    if (ok && out && cJSON_IsString(out) && out->valuestring) {
        cJSON_AddStringToObject(r, "output", out->valuestring);
        return;
    }
    cJSON *err = cJSON_GetObjectItem(root, "error");
    cJSON_AddStringToObject(r, "error",
                            (err && cJSON_IsString(err) && err->valuestring)
                                ? err->valuestring
                                : "tool failed");
    /* L0 产出的 err 三元组原样透传，上层据此分诊（N1 契约）。 */
    cJSON *eobj = cJSON_GetObjectItem(root, "err");
    cJSON *dup = cJSON_IsObject(eobj) ? cJSON_Duplicate(eobj, 1) : NULL;
    if (dup)
        cJSON_AddItemToObject(r, "err", dup);
}

static char *chat_reply(const char *result_json, int *ok)
{
    cJSON *root = cJSON_Parse(result_json);
    if (!root)
        return NULL;
    cJSON *err_code = cJSON_GetObjectItem(root, "err_code");
    cJSON *succ = cJSON_GetObjectItem(root, "success");
    cJSON *out_item = cJSON_GetObjectItem(root, "output");
    /* C-2：err_code 为准（缺失才回落 success）；tool_d 数字/布尔双形态都
     * 认非 0 为成功。成功但产出为空不记成功——空正文的 ✓ 与事实脱节。 */
    int reported = cJSON_IsNumber(err_code)
                       ? err_code->valueint == 0
                       : (succ && (cJSON_IsTrue(succ) || (cJSON_IsNumber(succ) && succ->valueint != 0)));
    int has_out = cJSON_IsString(out_item) && out_item->valuestring && out_item->valuestring[0];
    *ok = (reported && has_out) ? 1 : 0;
    cJSON *r = cJSON_CreateObject();
    char *out = NULL;
    if (r) {
        cJSON_AddBoolToObject(r, "ok", *ok);
        chat_fill(r, root, *ok);
        out = cJSON_PrintUnformatted(r);
        cJSON_Delete(r);
    }
    cJSON_Delete(root);
    return out;
}

/* 执行一个工具调用，返回回填模型的 result JSON（OWNER，AIRY_FREE）。
 * 架构约束（2026-08-25）：统一经 gateway 派发（tool.execute → gateway →
 * SYS_SVC_CALL → tool_d，带 ACL fail-closed），与 gateway agent.run 同一
 * 路径；不直连 tool.sock / builtin 库（那会绕过权限边界）。 */
char *cli_chat_exec_tool(const char *tool_id, const char *args_json, int *out_ok)
{
    if (!tool_id || !args_json)
        return chat_tool_deny(AIRY_ERR_INVALID_PARAM, "missing tool arguments", out_ok);

    airy_err_t perr = AIRY_ERR_OUT_OF_MEMORY;
    char *params_json = chat_params(tool_id, args_json, &perr);
    if (!params_json) {
        return chat_tool_deny(perr,
                              perr == AIRY_ERR_INVALID_PARAM ? "invalid tool arguments"
                                                             : "out of memory",
                              out_ok);
    }

    char *result_json = NULL;
    char job_id[64] = "";

    /* C-11：优先作业句柄（submit + poll），长任务不再被 30s 链路超时
     * 截断；submit 不可用时回退同步 execute，兼容旧网关/旧 tool_d。 */
    cli_trace("chat", "tool timeout tiers sync=%dms async=%dms (D-8)",
              cli_tmo_ms(CLI_TMO_TOOL_SYNC), cli_tmo_ms(CLI_TMO_TOOL_ASYNC));
    int job_ret = chat_job_submit(params_json, job_id, sizeof(job_id));
    if (job_ret == 0) {
        result_json = chat_job_wait(job_id);
        AIRY_FREE(params_json);
        if (!result_json) {
            cli_trace("chat", "%s tool job wait fail tool=%s id=%s", CLI_ICON_CROSS,
                      tool_id, job_id);
            return chat_tool_deny(AIRY_ETIMEDOUT, "tool job did not reach a final state",
                                  out_ok);
        }
    } else {
        int rpc_ret = cli_gw_call("tool.execute", params_json,
                                  cli_tmo_ms(CLI_TMO_TOOL_SYNC), &result_json);
        AIRY_FREE(params_json);
        if (rpc_ret != 0 || !result_json) {
            cli_trace("chat", "%s tool rpc fail tool=%s ret=%d (via gateway)", CLI_ICON_CROSS,
                      tool_id, rpc_ret);
            AIRY_FREE(result_json);
            /* cli_gw_call 已返回真实 AIRY 码（0.1.19 N1）：此处只补人类可读
             * 原文，网关未应答与工具业务失败由 class 分诊，不再统一误报不可达。 */
            const char *gw_err = cli_gw_last_err();
            return chat_tool_deny(rpc_ret != 0 ? rpc_ret : AIRY_ERR_PROTOCOL,
                                  gw_err[0] ? gw_err : "tool rpc failed (via gateway)", out_ok);
        }
    }

    /* daemon_rpc_call 已解包 JSON-RPC 的 result 字段：result_json 即
     * {"success":..,"output":"..","error":"..","exit_code":..}（2026-08-16
     * 实测：误以为带外层 "result" 导致解析失败，工具全部报 ✗）。 */
    int ok = 0;
    char *out_json = chat_reply(result_json, &ok);
    AIRY_FREE(result_json);
    if (!out_json)
        return chat_tool_deny(AIRY_ERR_PROTOCOL, "tool response parse failed", out_ok);

    cli_trace("chat", "%s tool exec tool=%s ok=%d resp=%.*s", ok ? CLI_ICON_CHECK : CLI_ICON_CROSS,
              tool_id, ok, (int)cli_utf8_safe_len(out_json, 120), out_json ? out_json : "");
    if (out_ok)
        *out_ok = ok;
    return out_json;
}

#endif /* AIRY_HAS_CJSON */
