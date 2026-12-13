// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_cmd_rpc.c
 * @brief /rpc 命令面：<ns>.<method> 切分与尾部 --timeout 解析。
 *
 * 自 airy_cli_cmd_system.c 拆出（0.1.21 G24）：本件只做命令面解析，
 * 实际调用经 cli_rpc_print 走网关；与 /daemons、/daemon、/stats 的
 * 视图渲染无共享状态。命令契约见 include/daemon_cmds.h。
 */

#include "daemon_cmds.h"
#include "airy_cli_cmd_internal.h"
#include "airy_memory.h"
#include "cli_render.h"

#include <string.h>


/* /rpc 尾部 "--timeout <秒>"（0.1.21 D-8）：摘出覆盖值并返回毫秒，剩余
 * 文本去掉该后缀后写入 out 作为 JSON 参数。未出现返回 0；缺值/非法或
 * 文本超出 cap 返回 -1。
 * out 恒被写入（含无 --timeout 与空参数两种情形）：调用方据 out[0] 判空，
 * 漏写会让其把未初始化栈内存当 JSON 发出，网关侧只能回 -32700。 */
/* 定位最后一个独立 "--timeout"（前为行首/空白）；未出现返回 NULL。 */
static const char *rpc_find_timeout(const char *in)
{
    const char *p = in;
    const char *tail = NULL;
    while ((p = strstr(p, "--timeout")) != NULL) {
        if (p == in || p[-1] == ' ' || p[-1] == '\t')
            tail = p;
        p += 9;
    }
    return tail;
}

/* 解析 "--timeout" 后的秒数（<=86400 且后缀仅空白）；0/-1。 */
static int rpc_parse_sec(const char *p, int *sec_out)
{
    int sec = 0;
    while (*p == ' ' || *p == '\t')
        p++;
    if (*p < '0' || *p > '9')
        return -1;
    while (*p >= '0' && *p <= '9') {
        sec = sec * 10 + (*p - '0');
        if (sec > 86400)
            return -1;
        p++;
    }
    while (*p == ' ' || *p == '\t')
        p++;
    if (sec <= 0 || *p != '\0')
        return -1;
    *sec_out = sec;
    return 0;
}

static int rpc_timeout_arg(const char *in, char *out, size_t cap)
{
    int sec = 0;
    size_t n;

    if (cap == 0)
        return -1;
    out[0] = '\0';
    const char *tail = rpc_find_timeout(in);
    if (!tail) {
        n = strlen(in);
        if (n + 1 > cap)
            return -1;
        AIRY_MEMCPY(out, in, n + 1);
        return 0;
    }
    if (rpc_parse_sec(tail + 9, &sec) != 0)
        return -1;
    n = (size_t)(tail - in);
    while (n > 0 && (in[n - 1] == ' ' || in[n - 1] == '\t'))
        n--;
    if (n + 1 > cap)
        return -1;
    AIRY_MEMCPY(out, in, n);
    out[n] = '\0';
    return sec * 1000;
}

int cmd_rpc(const char *arg, void *ctx)
{
    (void)ctx;
    if (!arg || arg[0] == '\0') {
        cli_print_status("Sub Agent:usage", "/rpc <ns>.<method> [json参数] [--timeout 秒]");
        cli_outf("    例: /rpc mem.search {\"query\":\"hello\"}\n");
        cli_outf("        /rpc cupolas.check_permission {\"agent_id\":\"a\",\"action\":\"read\","
               "\"resource\":\"fs:///tmp/x\"}\n");
        return 0;
    }
    const char *dot = strchr(arg, '.');
    if (!dot) {
        cli_print_line("Sub Agent:用法", "需要 <ns>.<method> 形式");
        return 0;
    }
    char ns[64];
    size_t ns_len = (size_t)(dot - arg);
    if (ns_len >= sizeof(ns)) ns_len = sizeof(ns) - 1;
    __builtin_memcpy(ns, arg, ns_len);
    ns[ns_len] = '\0';

    char ns_resolved[64];
    if (cli_ns_resolve(ns, ns_resolved, sizeof(ns_resolved)) != 0) {
        cli_print_line("Sub Agent:RPC",
                       "未知 daemon 命名空间，/daemons 查看在线列表");
        return 0;
    }

    const char *rest = dot + 1;
    char method[128];
    size_t mlen = 0;
    while (rest[mlen] && rest[mlen] != ' ') mlen++;
    if (mlen >= sizeof(method)) mlen = sizeof(method) - 1;
    __builtin_memcpy(method, rest, mlen);
    method[mlen] = '\0';

    const char *params = NULL;
    char params_buf[4096];
    int tmo_ms = 0;
    if (rest[mlen] == ' ') {
        tmo_ms = rpc_timeout_arg(rest + mlen + 1, params_buf, sizeof(params_buf));
        if (tmo_ms < 0) {
            cli_print_line("Sub Agent:用法",
                           "参数过长或 --timeout 需要 1..86400 的秒数");
            return 0;
        }
        params = params_buf[0] ? params_buf : NULL;
    }

    /* D-8：尾部 --timeout 对本次调用生效，结束后清除，避免污染后续命令。 */
    if (tmo_ms > 0)
        cli_tmo_set(tmo_ms);
    cli_rpc_print(ns_resolved, method, params);
    if (tmo_ms > 0)
        cli_tmo_set(0);
    return 0;
}
