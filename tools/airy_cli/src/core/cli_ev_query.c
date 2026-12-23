// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_ev_query.c
 * @brief stdin 观察面 query 输入帧：同步网关查询并回 query_result。
 *
 * 自 cli_ev_in.c 拆出（0.1.21 G24：输入面对照 500 行上限；查询走同步
 * 单次调用，与 prompt/paste/cancel 入队状态机解耦）。
 */

#include "cli_ev.h"
#include "cli_gw.h"
#include "cli_timeout.h"
#include "airy_memory.h"
#include "string_compat.h"

#include <string.h>

#define IN_QUERY_MS 3000

/* 观察面读：仅面板查询，同步取一次网关，回一帧 query_result。
 * 失败不回退重试，避免 TUI 查询节拍被拖长；id 由调用方生成并原样回显。 */
void cli_ev_in_query(const char *js, size_t n)
{
    char id[64];
    char method[64];
    char *params;
    char *res = NULL;
    char *pl;
    const char *err;
    size_t need;
    int rc;

    if (cli_ev_str(js, n, "id", id, sizeof(id)) <= 0) {
        (void)cli_ev_note("query frame without id");
        return;
    }
    if (cli_ev_str(js, n, "method", method, sizeof(method)) <= 0) {
        (void)cli_ev_note("query frame without method");
        return;
    }
    params = (char *)AIRY_MALLOC(n + 1);
    if (!params)
        return;
    if (cli_ev_obj(js, n, "params", params, n + 1) <= 0)
        params[0] = '\0';
    /* 观察查询保持 3s 上限；llm.complete 是模型生成（TUI 纯文本辅助轮），
     * 必须给足 think 档，否则 GRAD/GCCP 提问会被 3s 截断。 */
    rc = cli_gw_call(
        method, params[0] ? params : NULL,
        strcmp(method, "llm.complete") == 0 ? cli_tmo_method(method) : IN_QUERY_MS,
        &res);
    AIRY_FREE(params);
    /* 失败原因一次性取走（静态缓冲），两趟拼装复用同一份文本。 */
    err = rc == 0 ? NULL : cli_gw_err_take();
    need = cli_ev_query_payload(NULL, 0, id, rc == 0, res, err);
    pl = (char *)AIRY_MALLOC(need + 1);
    if (!pl) {
        AIRY_FREE(res);
        return;
    }
    (void)cli_ev_query_payload(pl, need + 1, id, rc == 0, res, err);
    AIRY_FREE(res);
    (void)cli_ev_emit("query_result", pl, need);
    AIRY_FREE(pl);
}
