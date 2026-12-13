/* SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd. */
/* SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 */

/**
 * @file cli_render_board.c
 * @brief 单行看板：状态图标 / 中文文案 / 进度条的紧凑呈现。
 *
 * 分层（0.1.21）：cli_render.c 保留输出原语、色门与状态辅助；本文件只把
 * （tag, id, state, progress）四个入参排成一行，不取数、不判终态。对外唯一
 * 入口 cli_board_line，契约在 include/cli_internal.h。
 */

#include "cli_internal.h"
#include "cli_render.h"

#include <stdio.h>
#include <string.h>

/* ---- 看板行 ---- */

/* 看板状态样式：颜色/图标/进度条是否高亮。 */
static void cli_board_style(const char *st, const char **col,
                                  const char **icon, int *bright)
{
    *col = cli_c(CLR_DIM);
    *icon = CLI_ICON_BULLET;
    *bright = 0;
    if (strcmp(st, "completed") == 0) {
        *col = cli_c(CLR_GREEN); *icon = CLI_ICON_CHECK; *bright = 1;
    } else if (strcmp(st, "failed") == 0) {
        *col = cli_c(CLR_RED); *icon = CLI_ICON_CROSS; *bright = 0;
    } else if (strcmp(st, "semantic_failed") == 0) {
        *col = cli_c(CLR_YELLOW); *icon = CLI_ICON_CROSS; *bright = 0;
    } else if (strcmp(st, "running") == 0 || strcmp(st, "active") == 0 ||
               strcmp(st, "queued") == 0) {
        *col = cli_c(CLR_DIM); *icon = CLI_ICON_DIAMOND;
    } else if (strcmp(st, "pending") == 0) {
        *col = cli_c(CLR_DIM); *icon = CLI_ICON_TODO;
    } else if (strcmp(st, "scheduled") == 0) {
        *col = cli_c(CLR_CYAN); *icon = CLI_ICON_CLOCK;
    } else if (strcmp(st, "canceled") == 0) {
        *col = cli_c(CLR_DIM); *icon = CLI_ICON_CANCEL;
    }
}

void cli_board_line(const char *tag, const char *id, const char *state, double progress)
{
    if (g_cli_print_mode)
        return;
    if (progress < 0.0) progress = 0.0;
    if (progress > 1.0) progress = 1.0;

    size_t filled = (size_t)(progress * 10.0);
    if (filled > 10) filled = 10;
    char bar[32];
    size_t bo = 0;
    for (size_t b = 0; b < 10; b++) {
        bo += (size_t)snprintf(bar + bo, sizeof(bar) - bo, "%s", b < filled ? "█" : "░");
    }

    const char *st = state ? state : "?";
    const char *st_col = NULL;
    const char *st_icon = NULL;
    int bar_bright = 0;
    cli_board_style(st, &st_col, &st_icon, &bar_bright);

    const char *g = cli_gutter(2);
    if (tag && tag[0])
        cli_outf("%s%s[%s]%s ", g, cli_c(CLR_DIM), tag, cli_c(CLR_RESET));
    cli_outf("%s%s %s%s%s ", st_col, st_icon, cli_c(CLR_RESET), cli_c(CLR_DIM),
             id ? id : "?");
    cli_outf("%s%s%s ", st_col, cli_state_cn(st), cli_c(CLR_RESET));
    cli_outf("%s[%s]%s %s%3.0f%%%s\n", cli_c(bar_bright ? CLR_GREEN : CLR_DIM), bar,
             cli_c(CLR_RESET), cli_c(bar_bright ? CLR_GREEN : CLR_DIM), progress * 100.0,
             cli_c(CLR_RESET));
}
