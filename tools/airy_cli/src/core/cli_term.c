// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_term.c
 * @brief Terminal capability probe implementation.
 *
 * Color level follows the common de-facto chain (NO_COLOR / TERM=dumb /
 * COLORTERM=truecolor / TERM=*256color / basic), so the CLI behaves
 * identically on a laptop, over SSH and in server logs.
 */

#include "cli_term.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <io.h>
#else
#include <unistd.h>
#endif

static int g_color_level = -1; /* -1 = not probed yet */
static int g_tty = -1;

/* Fixed bottom strip rows reserved below the scroll region (three-zone
 * layout: hero / dialogue / input). Only cli_term_header_unpin writes it. */
static int g_footer_lines = 0;

static void cli_term_probe(void)
{
    int level = CLI_TERM_COLOR_BASIC;

    const char *no_color = getenv("NO_COLOR");
    const char *term = getenv("TERM");
    const char *colorterm = getenv("COLORTERM");

    if (no_color && no_color[0] && strcmp(no_color, "0") != 0) {
        level = CLI_TERM_COLOR_NONE;
    } else if (term && (strcmp(term, "dumb") == 0 || term[0] == '\0')) {
        level = CLI_TERM_COLOR_NONE;
    } else if (colorterm && (strstr(colorterm, "truecolor") != NULL ||
                             strstr(colorterm, "24bit") != NULL)) {
        level = CLI_TERM_COLOR_TRUECOLOR;
    } else if (term && strstr(term, "256color") != NULL) {
        level = CLI_TERM_COLOR_256;
    }
    g_color_level = level;

#ifdef _WIN32
    g_tty = _isatty(_fileno(stdout)) != 0;
#else
    g_tty = isatty(fileno(stdout)) != 0;
#endif
}

#ifdef _WIN32
/* 兜底定义：Windows 10+ 的 VT 模式宏在旧 SDK / 老 mingw-w64 的
 * wincon.h 中可能缺失（_WIN32_WINNT 低于 0x0A00）。用官方数值，
 * #ifndef 保护避免与已定义冲突。 */
#ifndef ENABLE_VIRTUAL_TERMINAL_PROCESSING
#define ENABLE_VIRTUAL_TERMINAL_PROCESSING 0x0004
#endif
#ifndef ENABLE_VIRTUAL_TERMINAL_INPUT
#define ENABLE_VIRTUAL_TERMINAL_INPUT 0x0200
#endif
#endif

void cli_term_init(void)
{
    cli_term_probe();

#ifdef _WIN32
    /* Windows 10+ 现代控制台：启用 VT 序列（ANSI 转义输出）与 VT 输入
     * 序列（方向键/功能键以 ESC [ x 形式到达），并把代码页切到 UTF-8，
     * 使中文提示符/输入不依赖系统 ANSI 代码页。旧控制台（Win7/8）
     * SetConsoleMode 失败即静默降级——TUI 退化为行渲染，行为同 POSIX
     * 非 TTY 路径。 */
    HANDLE hout = GetStdHandle(STD_OUTPUT_HANDLE);
    if (hout != INVALID_HANDLE_VALUE) {
        DWORD mode = 0;
        if (GetConsoleMode(hout, &mode)) {
            mode |= ENABLE_VIRTUAL_TERMINAL_PROCESSING | ENABLE_PROCESSED_OUTPUT;
            SetConsoleMode(hout, mode);
        }
    }
    HANDLE hin = GetStdHandle(STD_INPUT_HANDLE);
    if (hin != INVALID_HANDLE_VALUE) {
        DWORD mode = 0;
        if (GetConsoleMode(hin, &mode)) {
            /* raw 输入（与 POSIX termios raw mode 对齐）：禁回显/行缓冲，
             * 禁 PROCESSED_INPUT（否则 Ctrl+C 变成进程中断，readline 收
             * 不到 0x03 取消键），禁 QUICK_EDIT（误点会进入选择模式卡死
             * 逐键输入）。 */
            mode |= ENABLE_VIRTUAL_TERMINAL_INPUT | ENABLE_EXTENDED_FLAGS;
            mode &= ~(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT |
                      ENABLE_PROCESSED_INPUT | ENABLE_QUICK_EDIT_MODE);
            SetConsoleMode(hin, mode);
        }
    }
    SetConsoleOutputCP(CP_UTF8);
    SetConsoleCP(CP_UTF8);
#endif
}

int cli_term_color_level(void)
{
    if (g_color_level < 0)
        cli_term_probe();
    return g_color_level;
}

int cli_color_enabled(void)
{
    if (cli_term_color_level() < CLI_TERM_COLOR_BASIC)
        return 0;
    if (cli_term_is_tty())
        return 1;
    /* Server-grade: piped / logged output stays monochrome even when the
     * environment advertises colors — color only means something on a TTY.
     * FORCE_COLOR overrides that explicitly (Claude Code / Codex parity). */
    const char *force = getenv("FORCE_COLOR");
    return force && force[0] && strcmp(force, "0") != 0;
}

int cli_term_is_tty(void)
{
    if (g_tty < 0)
        cli_term_probe();
    return g_tty;
}

void cli_term_title(const char *title)
{
    if (!title || !cli_term_is_tty())
        return;

    /* OSC 0 (xterm): set the terminal title; strip ESC so an untrusted
     * title cannot inject further escape sequences. */
    fputs("\033]0;", stdout);
    for (const char *p = title; *p; p++) {
        if (*p == '\033')
            break;
        fputc(*p, stdout);
    }
    fputs("\007", stdout);
    fflush(stdout);
}

#ifndef _WIN32
#include <sys/ioctl.h>
#endif

#ifdef _WIN32
/* 控制台窗口尺寸回填（句柄无效时保持原值）。 */
static void term_size_win(int *rows, int *cols)
{
    CONSOLE_SCREEN_BUFFER_INFO csbi;
    if (!GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &csbi))
        return;
    if (rows)
        *rows = csbi.srWindow.Bottom - csbi.srWindow.Top + 1;
    if (cols)
        *cols = csbi.srWindow.Right - csbi.srWindow.Left + 1;
}
#else
/* winsize 缺失时回退 COLUMNS/LINES，再退默认 80×24。 */
static void term_size_fallback(int *rows, int *cols)
{
    if (cols) {
        const char *env_cols = getenv("COLUMNS");
        int c = env_cols ? atoi(env_cols) : 0;
        *cols = (c > 0) ? c : 80;
    }
    if (rows) {
        const char *env_rows = getenv("LINES");
        int r = env_rows ? atoi(env_rows) : 0;
        *rows = (r > 0) ? r : 24;
    }
}
#endif

void cli_term_size(int *out_rows, int *out_cols)
{
    if (out_rows)
        *out_rows = 0;
    if (out_cols)
        *out_cols = 0;
    if (!cli_term_is_tty())
        return;

#ifdef _WIN32
    term_size_win(out_rows, out_cols);
#else
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0) {
        if (out_rows)
            *out_rows = ws.ws_row;
        if (out_cols)
            *out_cols = ws.ws_col;
        return;
    }
    /* PTY winsize 未设置（script/CI/非交互终端常为 0）时回退：
     * ① 环境变量 COLUMNS（多数 shell 导出）② 默认 80。否则折行计量
     * 依赖 cols=0 而失效，长行预览擦除不足导致最终形态与残留重叠
     * （2026-08-20 PTY 复现：fold_phys=1 而真实折行 22 行）。 */
    term_size_fallback(out_rows, out_cols);
#endif
}

void cli_term_cursor_to(int row, int col)
{
    if (!cli_term_is_tty())
        return;
    if (row < 1)
        row = 1;
    if (col < 1)
        col = 1;
    printf("\033[%d;%dH", row, col);
}

void cli_term_header_unpin(void)
{
    g_footer_lines = 0;
    if (!cli_term_is_tty())
        return;
    fputs("\033[r", stdout);
    /* 部分终端（tmux 等）在重置滚动区（DECSTBM 空参）时会把光标送回
     * 屏幕左上角；显式回到最后一行，保证后续输出（如退出横幅）继续
     * 画在对话结束处，而不是覆盖屏幕顶部的 hero 区。 */
    int rows = 0, cols = 0;
    cli_term_size(&rows, &cols);
    if (rows > 0)
        printf("\033[%d;1H", rows);
    fflush(stdout);
}

/* ---- fixed bottom input strip (three-zone layout helpers) ----
 *
 * 输入区：pin 时保留的底部行。这些助手只在「TTY + 已保留底部条」时生效，
 * 否则返回 0 / no-op，piped / logged 输出保持传统换行提示符布局。
 */

int cli_term_input_on(void)
{
    if (!cli_term_is_tty() || g_footer_lines <= 0)
        return 0;
    int rows = 0, cols = 0;
    cli_term_size(&rows, &cols);
    return (rows > g_footer_lines) ? 1 : 0;
}

int cli_term_input_begin(void)
{
    if (!cli_term_input_on())
        return 0;
    int rows = 0, cols = 0;
    cli_term_size(&rows, &cols);
    /* 三区布局（2026-08-19）：footer >= 2 时，倒数第二行画一条 dim
     * 分隔线，末行留给输入。对话滚动区止于 rows-footer，分隔线与
     * 输入行固定不动，hero / 对话 / 输入三区边界始终清晰。 */
    if (g_footer_lines >= 2 && cols > 0) {
        cli_term_cursor_to(rows - 1, 1);
        printf("\033[2K");
        printf("\033[2m");
        for (int c = 0; c < cols; c++)
            fputs("─", stdout); /* UTF-8 整字符（fputc 只写首字节会乱码） */
        printf("\033[0m");
    }
    /* 定位到末行并整行擦除，随后由调用方打印提示符。 */
    cli_term_cursor_to(rows, 1);
    printf("\033[2K");
    fflush(stdout);
    return 1;
}

void cli_term_input_submit(void)
{
    if (!cli_term_input_on())
        return;
    int rows = 0, cols = 0;
    cli_term_size(&rows, &cols);
    if (rows < 1)
        return;
    /* 擦除用户输入回显，光标回到滚动区末行，对话输出从那里继续流动，
     * 永不覆盖底部输入条。 */
    cli_term_cursor_to(rows, 1);
    printf("\033[2K");
    cli_term_cursor_to(rows - g_footer_lines, 1);
    fflush(stdout);
}

void cli_term_input_hop(void)
{
    if (!cli_term_input_on())
        return;
    int rows = 0, cols = 0;
    cli_term_size(&rows, &cols);
    if (rows < 1)
        return;
    /* 在底部输入条上打印内容（如占位提示符）后，把光标送回滚动区末行，
     * 后续流式输出从对话区继续，不会写进输入条。 */
    cli_term_cursor_to(rows - g_footer_lines, 1);
    fflush(stdout);
}

#ifndef _WIN32
/* ==================== 崩溃守卫（T-19，对标 T-03 的 C 版） ====================
 *
 * fatal 信号到达时若 CLI 正持有终端改性（raw mode / 滚动区 pin / alt
 * screen / 光标隐藏），进程一死终端就停留在损毁态。守卫在终止前尽力
 * 还原，然后重挂默认处置重发信号（core dump / 退出码语义不变）。
 */

#include <signal.h>
#include <termios.h>

static volatile sig_atomic_t g_crash_raw_active = 0;
static struct termios g_crash_raw_saved;

/* 无条件复位序列：滚动区（DECSTBM）/ bracketed paste / 硬件光标 /
 * 备用屏。未进入的状态写之为幂等 no-op，因此无需跟踪各状态位。 */
static const char k_crash_restore_seq[] =
    "\033[r"        /* 复位滚动区                 */
    "\033[?2004l"   /* 关 bracketed paste         */
    "\033[?25h"     /* 恢复硬件光标               */
    "\033[?1049l";  /* 退出备用屏                 */

static void cli_crash_restore_and_reraise(int sig)
{
    g_crash_raw_active = 0;
    /* tcsetattr 不在 POSIX 异步信号安全白名单，但实现为单个 ioctl、
     * 无锁无堆——崩溃处理器语境下的行业惯例（bash/ncurses 同款）。 */
    (void)tcsetattr(STDIN_FILENO, TCSANOW, &g_crash_raw_saved);
    ssize_t rc = write(STDOUT_FILENO, k_crash_restore_seq,
                       sizeof(k_crash_restore_seq) - 1);
    (void)rc;
    signal(sig, SIG_DFL);
    raise(sig);
}

void cli_term_note_raw_enter(const struct termios *saved_termios)
{
    if (saved_termios) {
        g_crash_raw_saved = *saved_termios;
        g_crash_raw_active = 1;
    }
}

void cli_term_note_raw_leave(void)
{
    g_crash_raw_active = 0;
}

void cli_term_crash_guard_install(void)
{
    static const int fatal_sigs[] = {SIGSEGV, SIGBUS, SIGABRT, SIGFPE, SIGILL};
    struct sigaction sa;
    __builtin_memset(&sa, 0, sizeof(sa));
    sa.sa_handler = cli_crash_restore_and_reraise;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    for (size_t i = 0; i < sizeof(fatal_sigs) / sizeof(fatal_sigs[0]); i++)
        sigaction(fatal_sigs[i], &sa, NULL);
}
#endif /* !_WIN32 */

/* ==================== 主题（浅色 / 深色） ====================
 * 探测与配色序列见 cli_theme.c：OSC 背景查询、明暗表与 cli_theme_seq
 * 已整件迁出；公入口契约仍在 include/cli_term.h，调用点零改动。 */

