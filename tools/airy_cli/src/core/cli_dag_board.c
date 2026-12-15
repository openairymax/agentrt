// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_dag_board.c
 * @brief airy_cli 任务执行域（看板面）：远端 DAG 逐节点实时看板的
 *        创建/销毁与快照 diff 打印。
 *
 * 按状态变化增量重印（无 200ms 刷屏），节点态四值图标语义：□ pending ·
 * ◇ running · ✓ completed · ✗ failed/canceled；semantic_failed 以半叉
 * 降级色区分。快照由 cli_dag.c 持有并传入，本件不发 RPC。
 */

#include "cli_internal.h"

#include "cli_dag_int.h"
#include "cli_prelude.h"

/* ==================== node-level progress board ====================
 * Per-node live board for remote DAGs (Claude Code convention): the poll
 * loop renders one compact line per node with a state icon and the goal,
 * re-printing a node only when its state actually changed (no 200ms spam).
 * State icons: □ pending · ◇ running · ✓ completed · ✗ failed/canceled.
 * The board is created per DAG (cli_dag_node_board_create), driven from
 * the polling loop and released when the DAG finishes. */

#define CLI_DAG_BOARD_MAX_NODES 64

typedef struct {
    char id[64];
    char status[16];
    int printed;
} cli_dag_board_node_t;

struct cli_dag_board_s {
    cli_dag_board_node_t nodes[CLI_DAG_BOARD_MAX_NODES];
    size_t node_count;
};

/* 节点态图标：semantic_failed（进程成功但无产出）以「半叉」降级色呈现，
 * 与 completed 绿、failed/canceled 红区分，让「跑完了但结果不可用」一眼可见。 */
static void cli_dag_board_icon_color(const char *status, const char **icon,
                                     const char **color)
{
    if (strcmp(status, "completed") == 0) {
        *icon = CLI_ICON_CHECK;
        *color = CLR_GREEN;
    } else if (strcmp(status, "failed") == 0 || strcmp(status, "canceled") == 0) {
        *icon = CLI_ICON_CROSS;
        *color = CLR_RED;
    } else if (strcmp(status, "semantic_failed") == 0) {
        *icon = CLI_ICON_CROSS;
        *color = CLR_YELLOW;
    } else if (strcmp(status, "running") == 0 || strcmp(status, "active") == 0 ||
               strcmp(status, "queued") == 0) {
        *icon = CLI_ICON_DIAMOND;
        *color = CLR_YELLOW;
    } else {
        *icon = CLI_ICON_TODO;
        *color = CLR_DIM;
    }
}

static void cli_dag_board_print(cli_dag_board_node_t *n, const char *goal)
{
    const char *icon, *color;
    cli_dag_board_icon_color(n->status, &icon, &color);
    cli_outf("%s%s%s%s %s%s%s %s%s%s\n", cli_gutter(4), cli_c(color), icon,
           cli_c(CLR_RESET), cli_c(CLR_CYAN), n->id, cli_c(CLR_RESET), cli_c(CLR_DIM),
           goal ? goal : "", cli_c(CLR_RESET));
}

cli_dag_board_t *cli_dag_node_board_create(void)
{
    cli_dag_board_t *b = (cli_dag_board_t *)AIRY_CALLOC(1, sizeof(cli_dag_board_t));
    return b;
}

void cli_dag_node_board_destroy(cli_dag_board_t *b)
{
    AIRY_FREE(b);
}

/* 查已注册节点槽，必要时在容量内新建；返回 NULL 表示无槽可用。 */
static cli_dag_board_node_t *board_slot(cli_dag_board_t *b, const char *id)
{
    cli_dag_board_node_t *slot = NULL;

    for (size_t k = 0; k < b->node_count; k++) {
        if (strcmp(b->nodes[k].id, id) == 0) {
            slot = &b->nodes[k];
            break;
        }
    }
    if (!slot && b->node_count < CLI_DAG_BOARD_MAX_NODES) {
        slot = &b->nodes[b->node_count++];
        AIRY_STRNCPY_TERM(slot->id, id, sizeof(slot->id));
        slot->printed = 0;
    }
    return slot;
}

/* Diff node states in a fetched snapshot against the last board state and
 * print every node whose state changed. Returns 0 while the DAG is still
 * active, 1 once a terminal state is observed (caller stops polling).
 * 0.1.17 R4-①: consumes the caller's snapshot instead of issuing its own
 * sched.dag_status RPC. */
int cli_dag_node_board_tick(cli_dag_board_t *b, const cli_dag_snapshot_t *snap)
{
    if (!b || !snap || !snap->root)
        return 0;

    const char *status = cli_dag_snapshot_state(snap);
    int terminal = cli_state_terminal(status);

    cJSON *nodes = cJSON_GetObjectItem(snap->root, "nodes");
    int nsz = (nodes && cJSON_IsArray(nodes)) ? cJSON_GetArraySize(nodes) : 0;
    if (nsz > CLI_DAG_BOARD_MAX_NODES)
        nsz = CLI_DAG_BOARD_MAX_NODES;

    for (int i = 0; i < nsz; i++) {
        cJSON *nj = cJSON_GetArrayItem(nodes, i);
        if (!nj)
            continue;
        const char *id_s = json_str(nj, "id", "?");
        const char *st_s = json_str(nj, "status", "pending");
        const char *goal_s = json_str(nj, "goal", "");

        /* Find or register the node slot. */
        cli_dag_board_node_t *slot = board_slot(b, id_s);
        if (!slot)
            continue;

        int changed = (strcmp(slot->status, st_s) != 0);
        AIRY_STRNCPY_TERM(slot->status, st_s, sizeof(slot->status));
        if (!slot->printed || changed) {
            slot->printed = 1;
            cli_dag_board_print(slot, goal_s);
        }
    }

    return terminal ? 1 : 0;
}
