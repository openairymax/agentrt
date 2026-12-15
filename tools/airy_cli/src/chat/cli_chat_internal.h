// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_chat_internal.h
 * @brief 聊天域内部共享头（域拆分：classify/finalize/reply 主流程）。
 *
 * 原 cli_chat.c（802 行）按功能域拆分后，跨文件共享的内部函数声明
 * 统一收敛于此；cli_internal.h 的公共 API 不变
 * （cli_classify_input 等公共原型仍在 cli_internal.h）。
 * 此头仅限 airy_cli/src 内部使用。
 */

#ifndef AIRY_CLI_CHAT_INTERNAL_H
#define AIRY_CLI_CHAT_INTERNAL_H

#include "cli_internal.h"

/* ---- 模型槽缓存（实现见 cli_chat.c；C-01 ⑤：cli_chat_stream.c 已退役，
 * 对话主路径改经网关 llm.complete 非流式单发，流式归一化/回调随域消亡） ---- */
const char *cli_chat_t1f_cached(void);
const char *cli_chat_think_name(void);

/* finalize 域（cli_chat_finalize.c）：最终回复渲染 / 历史写入 */
void cli_chat_reply_finalize(llm_response_t *final_resp, const char *input,
                             int stream_mode, int tool_rounds);

/* 工具回路域（0.1.21 G24：cli_chat_tools.c / cli_chat_tool_view.c /
 * cli_chat_tool_round.c 跨件契约）：执行编排、过程直印、回合渲染。 */
#ifdef AIRY_HAS_CJSON
#include <cjson/cJSON.h>

const char *cli_json_str(cJSON *o, const char *key);
char *cli_chat_exec_tool(const char *tool_id, const char *args_json, int *out_ok);
void cli_print_tool(const char *name, const char *detail, int ok, int done);
void cli_tool_report(const char *name, const char *json, int ok);
#endif

#endif /* AIRY_CLI_CHAT_INTERNAL_H */
