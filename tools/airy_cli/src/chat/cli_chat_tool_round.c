// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_chat_tool_round.c
 * @brief 聊天工具回合编排域：解析 tool_calls，执行并回填 role="tool" 消息。
 *
 * 0.1.21 G24：自 cli_chat_tools.c 拆出的回合编排面。工具执行在
 * cli_chat_tools.c，过程直印在 cli_chat_tool_view.c，跨件契约见
 * cli_chat_internal.h。
 */

#include "cli_internal.h"
#include "cli_chat_internal.h"

#include "cli_prelude.h"

#ifdef AIRY_HAS_CJSON
#include <cjson/cJSON.h>

/* 解析一轮 LLM 返回的 tool_calls，渲染 + 执行 + 回填消息缓冲。
 * 返回 0 = 本轮已消费（调用方应继续下一轮）；-1 = 终止（解析失败/无工具）。 */
int cli_chat_tool_round(cli_chat_msgbuf_t *b, const llm_response_t *resp)
{
    if (!resp || resp->choice_count == 0 || !resp->choices[0].tool_calls_json)
        return -1;
    cJSON *calls = cJSON_Parse(resp->choices[0].tool_calls_json);
    if (!calls || !cJSON_IsArray(calls)) {
        if (calls)
            cJSON_Delete(calls);
        return -1;
    }
    if (cJSON_GetArraySize(calls) == 0) {
        cJSON_Delete(calls);
        return -1;
    }

    /* assistant 消息：保留 content 与 reasoning_content，附 tool_calls
     * （OpenAI 续轮必需 tool_calls；DeepSeek thinking 缺 reasoning 报 400）。 */
    const llm_message_t *ch = &resp->choices[0];
    cli_trace("chat", "tool-round reasoning=%s tools=%zu",
              ch->reasoning_content ? "yes" : "no", strlen(ch->tool_calls_json));
    cli_msgbuf_push(b, "assistant", ch->content, NULL, ch->tool_calls_json,
                    ch->reasoning_content);

    cJSON *call = NULL;
    cJSON_ArrayForEach(call, calls)
    {
        cJSON *fn = cJSON_GetObjectItem(call, "function");
        const char *name = cli_json_str(fn, "name");
        const char *args = cli_json_str(fn, "arguments");
        const char *call_id = cli_json_str(call, "id");
        name = name ? name : "unknown";
        args = args ? args : "{}";
        /* 过程行只出动作名；参数与返回内容经 cli_trace 留档供诊断。 */
        cli_trace("chat", "tool call %s args=%.*s", name,
                  (int)cli_utf8_safe_len(args, 160), args);
        cli_print_tool(name, NULL, 0, 0);

        int ok = 0;
        char *rj = cli_chat_exec_tool(name, args, &ok);
        if (!rj)
            rj = AIRY_STRDUP("{\"ok\":false,\"error\":\"tool failed\"}");
        cli_tool_report(name, rj, ok);

        /* role="tool" 回填：带匹配 tool_call_id，超长按 UTF-8 边界截断。 */
        char trunc_buf[CLI_CHAT_TOOL_RESULT_CAP + 1];
        size_t n = cli_utf8_safe_len(rj, CLI_CHAT_TOOL_RESULT_CAP);
        AIRY_MEMCPY(trunc_buf, rj, n);
        trunc_buf[n] = '\0';
        cli_msgbuf_push(b, "tool", trunc_buf,
                        call_id ? call_id : "call_unknown", NULL, NULL);
        AIRY_FREE(rj);
    }
    cJSON_Delete(calls);
    return 0;
}

#endif /* AIRY_HAS_CJSON */
