/* SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd. */
/* SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 */

/**
 * @file cli_render_plan.c
 * @brief 静态执行计划的列表呈现：拓扑排序与逐节点两行渲染。
 *
 * 分层（0.1.21）：cli_render.c 保留输出原语、色门、宽度与状态辅助；本文件
 * 只把 airy_task_plan_t 排成可读列表，不改计划、不发请求。对外唯一入口
 * cli_print_plan_list，契约在 include/cli_render.h。
 */

#include "cli_render.h"
#include "cli_internal.h"

#include "airy_memory.h"

#include <stdio.h>
#include <string.h>

/* ---- 静态执行计划列表 ---- */

/* 按 id 在计划内查找节点下标（不存在返回 -1）。 */
static int cli_plan_node_index(const airy_task_plan_t *plan, const char *id)
{
    for (size_t i = 0; i < plan->task_plan_node_count; i++) {
        const airy_task_node_t *nd = plan->task_plan_nodes ? plan->task_plan_nodes[i] : NULL;
        if (nd && nd->task_node_id && strcmp(nd->task_node_id, id) == 0)
            return (int)i;
    }
    return -1;
}

/* 节点 idx 的全部依赖是否都来自已排序节点。计划外依赖、自环、空 id 或
 * 窗口 [0, count) 外的源视为已满足，保证排序必然终止；窗口守卫避免只排
 * 前 count 个节点的调用方越界读。 */
static int cli_plan_ready(const airy_task_plan_t *plan, size_t idx,
                          const unsigned char *ordered, size_t count)
{
    const airy_task_node_t *nd =
        plan->task_plan_nodes ? plan->task_plan_nodes[idx] : NULL;
    if (!nd || !nd->task_node_id)
        return 1;
    const char *target = nd->task_node_id;
    for (size_t d = 0; nd->task_node_depends_on && d < nd->task_node_depends_count; d++) {
        const char *src_id = nd->task_node_depends_on[d];
        if (!src_id || src_id[0] == '\0')
            continue;
        if (strcmp(src_id, target) == 0)
            continue;
        int src = cli_plan_node_index(plan, src_id);
        if (src >= 0 && (size_t)src < count && !ordered[src])
            return 0;
    }
    return 1;
}

/* 贪心拓扑排序：依赖在前，环/缺失源回落自然次序，渲染永不卡死。
 * scratch 为调用方提供的 count 字节零初始化工作区。返回 0 表示跳过渲染。 */
static int cli_plan_topo_build(const airy_task_plan_t *plan, size_t count, size_t *order,
                               unsigned char *scratch)
{
    if (!plan || !order || !scratch || count == 0 || plan->task_plan_node_count == 0)
        return 0;

    size_t placed = 0;
    for (size_t step = 0; step < count; step++) {
        size_t pick = (size_t)-1;
        for (size_t i = 0; i < count; i++) {
            if (scratch[i])
                continue;
            if (cli_plan_ready(plan, i, scratch, count)) {
                pick = i;
                break;
            }
        }
        if (pick == (size_t)-1)
            break;
        order[placed++] = pick;
        scratch[pick] = 1;
    }
    for (size_t i = 0; i < count && placed < count; i++) {
        if (!scratch[i]) {
            order[placed++] = i;
            scratch[i] = 1;
        }
    }
    return placed == count;
}

/* 节点依赖串：跳过空 id 与自依赖，返回 1 表示有依赖输出。 */
static int cli_render_plan_deps(const airy_task_node_t *nd, const char *nid,
                                char *deps, size_t cap)
{
    size_t dlen = 0;
    int has_dep = 0;
    deps[0] = '\0';
    for (size_t d = 0; nd->task_node_depends_on && d < nd->task_node_depends_count; d++) {
        const char *src_id = nd->task_node_depends_on[d];
        if (!src_id || src_id[0] == '\0')
            continue;
        if (strcmp(src_id, nid) == 0)
            continue;
        if (has_dep && dlen < cap - 2)
            dlen += (size_t)snprintf(deps + dlen, cap - dlen, ", ");
        if (!has_dep) {
            dlen = (size_t)snprintf(deps, cap, "  %s←%s ",
                                    cli_c(CLR_DIM), cli_c(CLR_RESET));
            has_dep = 1;
        }
        if (dlen < cap - 2)
            dlen += (size_t)snprintf(deps + dlen, cap - dlen, "%s%s%s",
                                     cli_c(CLR_CYAN), src_id, cli_c(CLR_DIM));
    }
    return has_dep;
}

/* 计划单节点两行渲染：序号/目标/处理器 + 依赖串。 */
static void cli_render_plan_node(const airy_task_node_t *nd, size_t idx, const char *ig)
{
    const char *nid = (nd->task_node_id && nd->task_node_id[0]) ? nd->task_node_id : "node";
    char handler[96] = "";
    cli_node_handler(nd, handler, sizeof(handler));
    const char *goal = nd->task_node_goal ? nd->task_node_goal : "";

    cli_outf("%s%s%s%s %zu. %s%s%s  %s%s[%s]%s",
             ig, cli_c(CLR_DIM), CLI_ICON_TODO, cli_c(CLR_RESET),
             idx + 1,
             cli_c(CLR_RESET), goal, cli_c(CLR_DIM),
             cli_c(CLR_DIM), handler[0] ? handler : "?", cli_c(CLR_DIM), cli_c(CLR_RESET));

    char deps[128];
    int has_dep = cli_render_plan_deps(nd, nid, deps, sizeof(deps));
    cli_outf("%s\n", has_dep ? deps : "");
}

void cli_print_plan_list(const airy_task_plan_t *plan)
{
    if (g_cli_print_mode)
        return;
    if (!plan || plan->task_plan_node_count == 0) {
        cli_print_line("Sub plan Agent", "Empty plan, nothing to execute.");
        return;
    }

    const size_t n = plan->task_plan_node_count;
    const char *g = cli_gutter(2);

    cli_outf("%s%s%s %s执行计划%s %s(%zu nodes, %zu deps)%s\n",
             g, cli_c(CLR_CYAN), CLI_ICON_DIAMOND,
             cli_c(CLR_RESET), cli_c(CLR_DIM), cli_c(CLR_DIM),
             n, cli_plan_deps_count(plan), cli_c(CLR_RESET));

    size_t *order = (size_t *)AIRY_MALLOC(n * sizeof(size_t));
    unsigned char *scratch = (unsigned char *)AIRY_CALLOC(n, 1);
    if (!order || !scratch || !cli_plan_topo_build(plan, n, order, scratch)) {
        AIRY_FREE(order);
        AIRY_FREE(scratch);
        return;
    }

    const char *ig = cli_gutter(4);
    for (size_t r = 0; r < n; r++) {
        const airy_task_node_t *nd = plan->task_plan_nodes ? plan->task_plan_nodes[order[r]] : NULL;
        if (!nd)
            continue;
        cli_render_plan_node(nd, r, ig);
    }

    AIRY_FREE(order);
    AIRY_FREE(scratch);
}
