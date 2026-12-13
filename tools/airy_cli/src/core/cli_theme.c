/* SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd. */
/* SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 */

/**
 * @file cli_theme.c
 * @brief 主题（浅色 / 深色）探测与配色序列解析。
 *
 * 分层（0.1.21）：cli_term.c 保留能力探测、尺寸、光标、输入行与崩溃守卫；
 * 本文件只管「终端背景是浅还是深」以及由此选出的 SGR 序列。公入口
 * cli_theme_init / cli_theme_seq 契约在 include/cli_term.h，调用点零改动。
 */

#include "cli_term.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <poll.h>
#include <termios.h>
#include <unistd.h>
#endif

/* ==================== 主题（浅色 / 深色，2026-08-25） ====================
 *
 * 配色随终端背景自适应：深色背景用高对比亮色，浅色背景切到深色调
 * （256 色前景），分隔块背景换浅色变体，保证两种终端下角色标签与
 * 背景块都可读。CLR_* 宏经 cli_theme_seq() 解析，调用点零改动。
 */

static cli_theme_mode_t g_theme_mode = CLI_THEME_AUTO;
static int g_theme_probed = 0;

/* 深色主题（默认）：与历史 16 色 / 256 色深底配色一致。 */
static const char *const k_theme_dark[CLI_TH_COUNT] = {
    [CLI_TH_BOLD]      = "\033[1m",
    [CLI_TH_DIM]       = "\033[2m",
    [CLI_TH_UNDERLINE] = "\033[4m",
    [CLI_TH_CYAN]      = "\033[36m",
    [CLI_TH_GREEN]     = "\033[32m",
    [CLI_TH_YELLOW]    = "\033[33m",
    [CLI_TH_RED]       = "\033[31m",
    [CLI_TH_MAGENTA]   = "\033[35m",
    [CLI_TH_BLUE]      = "\033[34m",
    [CLI_TH_BG_GRAY]   = "\033[48;5;236m",
    [CLI_TH_BG_BLUE]   = "\033[48;5;24m",
    [CLI_TH_REVERSE]   = "\033[7m",
    [CLI_TH_RESET]     = "\033[0m",
};

/* 浅色主题：前景用 256 色深色调（浅底上保持对比度），背景块换浅色。 */
static const char *const k_theme_light[CLI_TH_COUNT] = {
    [CLI_TH_BOLD]      = "\033[1m",
    [CLI_TH_DIM]       = "\033[2m",
    [CLI_TH_UNDERLINE] = "\033[4m",
    [CLI_TH_CYAN]      = "\033[38;5;30m",   /* 深青 */
    [CLI_TH_GREEN]     = "\033[38;5;28m",   /* 深绿 */
    [CLI_TH_YELLOW]    = "\033[38;5;130m",  /* 深黄/棕 */
    [CLI_TH_RED]       = "\033[38;5;124m",  /* 深红 */
    [CLI_TH_MAGENTA]   = "\033[38;5;90m",   /* 深紫 */
    [CLI_TH_BLUE]      = "\033[38;5;25m",   /* 深蓝 */
    [CLI_TH_BG_GRAY]   = "\033[48;5;250m",  /* 浅灰 */
    [CLI_TH_BG_BLUE]   = "\033[48;5;117m",  /* 浅蓝 */
    [CLI_TH_REVERSE]   = "\033[7m",
    [CLI_TH_RESET]     = "\033[0m",
};

#ifndef _WIN32
#include <poll.h>
#include <termios.h>

/* 读净 OSC 应答（BEL/ST 终止或超时），返回写入字节数。 */
static size_t term_read_osc(char *buf, size_t cap)
{
    size_t used = 0;
    /* 循环条件预留 2 字节：ESC 分支单轮最多追加 2 字节（ESC + 下一字节），
     * 上限 used ≤ 127 保证 buf[used]='\0' 不越界。 */
    while (used + 2 < cap) {
        struct pollfd pfd;
        pfd.fd = STDIN_FILENO;
        pfd.events = POLLIN;
        if (poll(&pfd, 1, 300) <= 0)
            break;
        char ch;
        if (read(STDIN_FILENO, &ch, 1) != 1)
            break;
        if (ch == 0x07)                 /* BEL：OSC 终止 */
            break;
        if (ch == 0x1b) {               /* ESC：可能 ESC \ (ST) */
            buf[used++] = ch;
            struct pollfd p2;
            p2.fd = STDIN_FILENO;
            p2.events = POLLIN;
            if (poll(&p2, 1, 300) > 0 &&
                read(STDIN_FILENO, &ch, 1) == 1) {
                buf[used++] = ch;
                if (ch == '\\')         /* ST：结束 */
                    break;
            }
            continue;
        }
        buf[used++] = ch;
    }
    return used;
}

/* 解析 "rgb:RR/GG/BB"：每段 1~4 位 hex，返回 1 成功。 */
static int term_parse_bg(const char *buf, unsigned char *or, unsigned char *og,
                         unsigned char *ob)
{
    const char *p = strstr(buf, "rgb:");
    if (!p)
        return 0;
    p += 4;
    /* S5 修复：响应提前终止（如 "rgb:ff"）时循环 break，剩余分量未写入；
     * 未初始化读为 UB。零初始化——缺省分量按黑色处理。 */
    unsigned int vals[3] = {0, 0, 0};
    for (int i = 0; i < 3; i++) {
        char *end = NULL;
        unsigned long v = strtoul(p, &end, 16);
        if (end == p)
            return 0;
        /* 1 位 hex（如 "f"）按 ANSI 惯例放大到 0xff */
        unsigned int width = (unsigned int)(end - p);
        if (width <= 1 && v <= 0xf)
            v = (v << 4) | v;
        vals[i] = (unsigned int)(v > 255 ? v / 257 : v); /* 4 位 hex → 8 位 */
        if (*end == '\0' || i == 2)
            break;
        p = end + 1; /* 跳过 '/' */
    }
    *or = (unsigned char)vals[0];
    *og = (unsigned char)vals[1];
    *ob = (unsigned char)vals[2];
    return 1;
}

/* OSC 11 背景色查询（xterm/kitty/ghostty 等）：发出查询后在 300ms 内
 * 等待响应（poll 超时防止不支持 OSC 的终端阻塞启动）。响应形如
 *   ESC ] 11 ; rgb:RRRR/GGGG/BBBB ESC \
 * 每段 1~4 位 hex（xterm 用 4 位）；取前 2 位 hex 归一化到 0-255。
 *
 * 0.1.14 修复（社区实证乱码）：查询期间必须关 ECHO/ICANON——否则终端
 * 应答被 tty 回显成 `^[]11;rgb:...`，且行缓冲下 read 会一直等到换行；
 * 并且必须读到 BEL/ST 终止符为止（无论解析成败都读净），否则迟到应答
 * 滞留输入队列，稍后被按键解析器当作普通字符显示（如 F8 重挂载后
 * 出现 `11;rgb:ffff/ffff/ffff`）。 */
static int term_query_bg(unsigned char *or, unsigned char *og,
                                     unsigned char *ob)
{
    if (!cli_term_is_tty())
        return 0;

    struct termios saved, raw;
    int have_tio = (tcgetattr(STDIN_FILENO, &saved) == 0);
    if (have_tio) {
        raw = saved;
        raw.c_lflag &= ~(ICANON | ECHO);
        raw.c_cc[VMIN] = 1;
        raw.c_cc[VTIME] = 0;
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &raw);
    }

    fputs("\033]11;?\033\\", stdout);
    fflush(stdout);

    char buf[128];
    size_t used = term_read_osc(buf, sizeof(buf));

    if (have_tio)
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &saved);

    if (used == 0)
        return 0;
    buf[used] = '\0';
    return term_parse_bg(buf, or, og, ob);
}
#endif

void cli_theme_init(void)
{
    if (g_theme_probed)
        return;
    g_theme_probed = 1;

    const char *env = getenv("AIRY_CLI_THEME");
    if (env && env[0]) {
        if (strcmp(env, "light") == 0) {
            g_theme_mode = CLI_THEME_LIGHT;
            return;
        }
        if (strcmp(env, "dark") == 0) {
            g_theme_mode = CLI_THEME_DARK;
            return;
        }
        /* auto / 其他取值：继续检测 */
    }
    g_theme_mode = CLI_THEME_DARK; /* 无 TTY / 检测失败兜底 */
#ifdef _WIN32
    /* Windows 经典控制台 / Windows Terminal 用 COLORFGBG 暴露背景色
     * （"fg;bg"，bg 0-15；>=7 即浅色）。 */
    const char *cfbg = getenv("COLORFGBG");
    if (cfbg && cfbg[0]) {
        const char *slash = strrchr(cfbg, ';');
        int bg = slash ? atoi(slash + 1) : atoi(cfbg);
        if (bg >= 7)
            g_theme_mode = CLI_THEME_LIGHT;
    }
#else
    unsigned char r = 0, g = 0, b = 0;
    if (term_query_bg(&r, &g, &b)) {
        double lum = (0.299 * (double)r + 0.587 * (double)g + 0.114 * (double)b) / 255.0;
        g_theme_mode = (lum >= 0.5) ? CLI_THEME_LIGHT : CLI_THEME_DARK;
    }
#endif
}

const char *cli_theme_seq(cli_theme_t th)
{
    if ((int)th < 0 || (int)th >= CLI_TH_COUNT)
        return "\033[0m";
    if (!cli_color_enabled())
        return "";
    return (g_theme_mode == CLI_THEME_LIGHT) ? k_theme_light[th] : k_theme_dark[th];
}
