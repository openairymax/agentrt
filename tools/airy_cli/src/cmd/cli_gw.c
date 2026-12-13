/* SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd. */
/* SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 */

/**
 * @file cli_gw.c
 * @brief 网关客户端传输层：端点解析 + 一次 HTTP/1.1 交换的编排。
 *
 * 架构约束（2026-08-25）：所有客户端必须经 gateway 派发，禁止直连 daemon
 * socket。airy_cli 不依赖 curl，本模块用 POSIX / Winsock 原生 socket 实现
 * 一次 HTTP/1.1 交换：端点解析（含端口漂移）、接收、正文切出。
 *
 * 分层（0.1.19 §452 拆分；0.1.21 G24 再拆）：本文件只管端点解析、响应
 * 接收与交换编排，不解析 JSON-RPC 语义；建连/请求构造/发送/关连接在
 * cli_gw_io.c，JSON-RPC 信封与失败分诊在 cli_gw_rpc.c，三者以
 * cli_gw_int.h 为唯一契约。
 */

#include "airy_memory.h"
#include "airy_defaults.h"
#include "cli_gw.h"
#include "cli_gw_int.h"
#include "platform.h"
#include "string_compat.h"

#include <signal.h> /* sig_atomic_t（g_cli_cancel 类型 SSoT） */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* 建连与请求发送已移至 cli_gw_io.c，此处只需接收侧的最小头面。 */
#ifdef _WIN32
#include <winsock2.h>
#else
#include <errno.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

#define CLI_GW_DEFAULT_HOST "127.0.0.1"
/* 端口 SSoT：commons airy_defaults.h 为唯一权威（禁止复刻字面量）。 */
#define CLI_GW_DEFAULT_PORT AIRY_PORT_GATEWAY_HTTP
#define CLI_GW_RECV_CHUNK 8192
#define CLI_GW_MAX_BODY (64u * 1024u * 1024u) /* 64MiB 响应上限 */

/* SIGINT 取消标志（main.c 拥有，cli_internal.h SSoT 声明 extern）：cmd 域
 * 仅读，接收等待循环中命中即中断。 */
extern volatile sig_atomic_t g_cli_cancel;

/* 端口文件路径：安装根 SSoT 由 platform_paths 解析（AIRY_HOME / install.env
 * 发现 / 用户主目录逐级回落），客户端与服务端同源，禁止本地再拼一套。 */
static void cli_gw_port_path(char *path, size_t cap)
{
    snprintf(path, cap, "%s/run/gateway.port", airy_home_dir());
}

/* 端口文件内容 → 端口号（仅接受纯数字，非法返回 -1）。 */
static int cli_gw_parse_port(const char *buf)
{
    int p = 0;
    for (const char *s = buf; *s; s++) {
        if (*s == '\n' || *s == '\r')
            break;
        if (*s < '0' || *s > '9')
            return -1;
        p = p * 10 + (*s - '0');
    }
    return (p > 0 && p <= 65535) ? p : -1;
}

/* 读取 $AIRY_HOME/run/gateway.port（完整启动器在端口漂移后固化实际端口）。
 * 0.1.6h：gateway 被占漂移后，CLI 回退默认端口若与监听不一致会误报
 * "网关不在线"；与 TUI/轻量启动器同源读取，根治端口漂移断连。 */
static int cli_gw_read_runtime_port(void)
{
    char path[512];
    cli_gw_port_path(path, sizeof(path));
    FILE *fp = fopen(path, "r");
    if (!fp)
        return -1;
    char buf[32] = "";
    if (fgets(buf, sizeof(buf), fp) == NULL) {
        fclose(fp);
        return -1;
    }
    fclose(fp);
    return cli_gw_parse_port(buf);
}

void cli_gw_endpoint(char *host, size_t host_len, int *port)
{
    *port = CLI_GW_DEFAULT_PORT;
    AIRY_STRNCPY_TERM(host, CLI_GW_DEFAULT_HOST, host_len);
    const char *gw = getenv("AIRY_GATEWAY_URL");
    if (!gw || !*gw) {
        /* 0.1.6h：无显式 URL 时读取运行时实际端口（端口漂移兼容） */
        int rp = cli_gw_read_runtime_port();
        if (rp > 0)
            *port = rp;
        return;
    }
    /* 支持 http://host:port / host:port 两种形态 */
    const char *h = strstr(gw, "://");
    const char *start = h ? h + 3 : gw;
    const char *colon = strrchr(start, ':');
    if (colon) {
        size_t hlen = (size_t)(colon - start);
        if (hlen > 0 && hlen < host_len)
            AIRY_STRNCPY_TERM(host, start, hlen + 1);
        else
            AIRY_STRNCPY_TERM(host, start, host_len);
        if (colon[1])
            *port = atoi(colon + 1);
    } else {
        AIRY_STRNCPY_TERM(host, start, host_len);
    }
    if (*port <= 0 || *port > 65535)
        *port = CLI_GW_DEFAULT_PORT;
}

/* 建连、请求头构造与发送、关连接在 cli_gw_io.c；本文件只保留端点解析、
 * 响应接收与一次交换的编排，两者共用 include/cli_gw_int.h。 */

/* ── HTTP 响应接收 + 正文切出（返回 malloc'd body，调用方 AIRY_FREE）── */

/* 接收累积态：响应缓冲与解析进度随一次 exchange 存活，栈上持有。完成
 * 判定统一为 (len - body_off) >= content_len（旧 POSIX 腿用固定 4 近似
 * body_off，大响应头下会提前 break）。 */
typedef struct {
    char *buf;
    size_t cap;
    size_t len;
    size_t body_off;
    size_t content_len;
    long long budget;
    long long quantum; /* 续期后的单轮预算（=初始 timeout_ms） */
    int renewals;      /* 剩余可续期次数 */
    int header_done;
    int chunked;
} gw_rx_t;

/* 平台读腿的返回细分：0=已读到（*out 为 0 表示结束），1=继续等待。 */
#define GW_RX_ERROR (-1)
#define GW_RX_CANCEL (-2)
#define GW_RX_TIMEOUT (-3)
#define GW_RX_MORE 1

/* 解析响应头（仅首次）：定位头结束、Content-Length 与 chunked 标记。 */
static void gw_rx_hdr(gw_rx_t *rx)
{
    char *he = memmem(rx->buf, rx->len, "\r\n\r\n", 4);
    size_t hlen;
    char *cl;

    if (!he)
        return;
    rx->header_done = 1;
    hlen = (size_t)(he - rx->buf) + 4;
    rx->body_off = hlen;
    cl = memmem(rx->buf, hlen, "Content-Length:", 15);
    if (!cl)
        cl = memmem(rx->buf, hlen, "content-length:", 15);
    if (cl)
        rx->content_len = (size_t)strtoull(cl + 15, NULL, 10);
    if (memmem(rx->buf, hlen, "Transfer-Encoding:", 18) &&
        memmem(rx->buf, hlen, "chunked", 7))
        rx->chunked = 1;
}

/* 追加 n 字节到接收缓冲，并按 Content-Length / chunked 判定是否收全。
 * 返回 1=响应完整；0=继续接收；-1=超过 CLI_GW_MAX_BODY 或扩容失败。 */
static int gw_recv_feed(gw_rx_t *rx, size_t n)
{
    rx->len += n;
    if (rx->len >= rx->cap) {
        size_t cap = rx->cap * 2;
        char *nb;

        if (cap > CLI_GW_MAX_BODY) {
            AIRY_FREE(rx->buf);
            rx->buf = NULL;
            return -1;
        }
        nb = (char *)AIRY_REALLOC(rx->buf, cap);
        if (!nb) {
            AIRY_FREE(rx->buf);
            rx->buf = NULL;
            return -1;
        }
        rx->buf = nb;
        rx->cap = cap;
    }

    if (!rx->header_done)
        gw_rx_hdr(rx);
    if (!rx->chunked && rx->content_len > 0 &&
        (rx->len - rx->body_off) >= rx->content_len)
        return 1;
    if (!rx->chunked && rx->content_len == 0 && rx->body_off &&
        rx->len > rx->body_off)
        return 1;
    return 0;
}

#ifdef _WIN32
/* Winsock 读腿：非阻塞 recv；WSAEWOULDBLOCK 以 10ms 步进扣减预算。 */
static int gw_rd_win(int fd, gw_rx_t *rx, ssize_t *out)
{
    *out = recv(fd, rx->buf + rx->len, (int)(rx->cap - rx->len), 0);
    if (*out >= 0)
        return 0;
    if (WSAGetLastError() != WSAEWOULDBLOCK) {
        *out = 0;
        return 0;
    }
    Sleep(10);
    rx->budget -= 10;
    return GW_RX_MORE;
}
#else
/* POSIX 读腿：poll ≤100ms 后 recv；空转窗口继续等待直至总预算耗尽
 * （0.1.14 修复：原实现 poll 返回 0 即 break，响应到达前的任何 >100ms
 * 空闲都会被提前判死，误报"网关不在线"）。 */
static int gw_rd_posix(int fd, gw_rx_t *rx, ssize_t *out)
{
    struct pollfd pfd = { fd, POLLIN, 0 };
    int wait = (int)(rx->budget > 100 ? 100 : rx->budget);
    int pr = poll(&pfd, 1, wait);

    if (pr < 0)
        return (errno == EINTR) ? GW_RX_MORE : 0;
    if (pr == 0) {
        rx->budget -= wait;
        return GW_RX_MORE;
    }
    *out = recv(fd, rx->buf + rx->len, rx->cap - rx->len, 0);
    if (*out >= 0)
        return 0;
    if (errno == EINTR)
        return GW_RX_MORE;
    *out = 0;
    return 0;
}
#endif

#ifdef _WIN32
#define GW_RD(fd, rx, out) gw_rd_win((fd), (rx), (out))
#else
#define GW_RD(fd, rx, out) gw_rd_posix((fd), (rx), (out))
#endif

/* 接收主循环：平台读腿只负责一次等待+读取，完成判定与预算语义集中在此。
 * 续期轮询（T-19）：预算量子耗尽可能续期 renewals 次——think.orchestrate
 * 等长管线在服务端单步超时即收尾应答，总时长可达量子的有限倍数；客户端
 * 不定长斩首，改为继续轮询同一连接（SIGINT 取消与对端关连接不续期）。 */
static int gw_rx_loop(int fd, gw_rx_t *rx)
{
    for (;;) {
        ssize_t n = 0;
        int rc;

        if (g_cli_cancel)
            return GW_RX_CANCEL;
        if (GW_RD(fd, rx, &n) == GW_RX_MORE) {
            if (rx->budget > 0)
                continue;
            if (rx->renewals <= 0)
                return GW_RX_TIMEOUT;
            rx->renewals--;
            rx->budget = rx->quantum;
            continue;
        }
        if (n == 0)
            return 0;
        rc = gw_recv_feed(rx, (size_t)n);
        if (rc < 0)
            return GW_RX_ERROR;
        if (rc > 0)
            return 0;
    }
}

/* 解析状态行 "HTTP/1.x NNN ..."（仅头部区间，resp 未必以 NUL 结尾）。
 * 返回 100~599；无法识别返回 0（由调用方按未知处理）。 */
static int cli_gw_status_line(const char *resp, size_t hlen)
{
    if (!resp || hlen < 12 || memcmp(resp, "HTTP/", 5) != 0)
        return 0;
    const char *sp = (const char *)memchr(resp, ' ', hlen);
    if (!sp || (size_t)(sp - resp) + 4 > hlen)
        return 0;
    const char *c = sp + 1;
    if (c[0] < '1' || c[0] > '5' || c[1] < '0' || c[1] > '9' || c[2] < '0' || c[2] > '9')
        return 0;
    return (c[0] - '0') * 100 + (c[1] - '0') * 10 + (c[2] - '0');
}

/* 接收态初始化：缓冲初值 CLI_GW_RECV_CHUNK，预算量子 timeout_ms，
 * 可续期 renewals 次（0=定长预算）。 */
static int gw_rx_init(gw_rx_t *rx, int timeout_ms, int renewals)
{
    AIRY_MEMSET(rx, 0, sizeof(*rx));
    rx->buf = (char *)AIRY_MALLOC(CLI_GW_RECV_CHUNK);
    if (!rx->buf)
        return -1;
    rx->cap = CLI_GW_RECV_CHUNK;
    rx->quantum = (long long)timeout_ms;
    rx->budget = (long long)timeout_ms;
    rx->renewals = renewals;
    return 0;
}

/* chunked 正文解码（CLI 侧 SSE 场景），返回 malloc'd 缓冲。 */
static char *gw_chunked_plain(const char *body, size_t body_len, size_t *out_len)
{
    char *out = (char *)AIRY_MALLOC(body_len + 1);
    size_t o = 0;
    char *p = (char *)body;
    char *end = (char *)body + body_len;

    if (!out)
        return NULL;
    while (p < end) {
        char *nl = memmem(p, (size_t)(end - p), "\r\n", 2);
        size_t sz;

        if (!nl)
            break;
        sz = (size_t)strtoull(p, NULL, 16);
        if (sz == 0)
            break;
        if ((size_t)(end - (nl + 2)) < sz)
            break;
        __builtin_memcpy(out + o, nl + 2, sz);
        o += sz;
        p = nl + 2 + sz + 2;
    }
    out[o] = '\0';
    *out_len = o;
    return out;
}

/* 非 chunked 正文复制（补 NUL 结尾）。 */
static char *gw_body_dup(const char *body, size_t body_len, size_t *out_len)
{
    char *out = (char *)AIRY_MALLOC(body_len + 1);

    if (!out)
        return NULL;
    __builtin_memcpy(out, body, body_len);
    out[body_len] = '\0';
    *out_len = body_len;
    return out;
}

/* 从接收态切出正文：定位头部、填状态码、按 chunked 解码。
 * 返回 0=成功；CLI_GW_EXCH_TIMEOUT=无完整头部且预算耗尽；-1=失败。 */
static int gw_body_take(gw_rx_t *rx, char **out_body, size_t *out_len, int *out_status)
{
    char *he;
    size_t hlen;
    size_t olen = 0;
    char *out;

    if (rx->len == 0)
        return (rx->budget <= 0) ? CLI_GW_EXCH_TIMEOUT : -1;
    he = memmem(rx->buf, rx->len, "\r\n\r\n", 4);
    if (!he)
        return (rx->budget <= 0) ? CLI_GW_EXCH_TIMEOUT : -1;
    hlen = (size_t)(he - rx->buf) + 4;
    if (out_status)
        *out_status = cli_gw_status_line(rx->buf, (size_t)(he - rx->buf));
    if (rx->chunked)
        out = gw_chunked_plain(rx->buf + hlen, rx->len - hlen, &olen);
    else
        out = gw_body_dup(rx->buf + hlen, rx->len - hlen, &olen);
    if (!out)
        return -1;
    *out_body = out;
    *out_len = olen;
    return 0;
}

/* 一次完整交换：建连 → 发请求 → 收响应 → 切正文 → 关连接。 */
int cli_gw_exchange(const char *method, const char *host, int port, const char *path,
                    const char *body, int timeout_ms, int renewals, char **out_body,
                    size_t *out_body_len, int *out_status)
{
    char req[512];
    int reqn;
    int fd;
    gw_rx_t rx;
    int rc;

    *out_body = NULL;
    *out_body_len = 0;
    if (out_status)
        *out_status = 0;
    reqn = cli_gw_req_build(method, host, port, path, body, req, sizeof(req));
    if (reqn < 0)
        return -1;
    fd = cli_gw_conn_open(host, port, timeout_ms);
    if (fd < 0)
        return -1;
    if (cli_gw_req_send(fd, req, (size_t)reqn, body) != 0 ||
        gw_rx_init(&rx, timeout_ms, renewals) != 0) {
        cli_gw_conn_close(fd);
        return -1;
    }
    rc = gw_rx_loop(fd, &rx);
    cli_gw_conn_close(fd);
    if (rc == GW_RX_CANCEL) {
        AIRY_FREE(rx.buf);
        return CLI_GW_EXCH_CANCELED;
    }
    if (rc == GW_RX_ERROR) {
        AIRY_FREE(rx.buf);
        return -1;
    }
    if (rc == GW_RX_TIMEOUT) {
        AIRY_FREE(rx.buf);
        return CLI_GW_EXCH_TIMEOUT;
    }
    rc = gw_body_take(&rx, out_body, out_body_len, out_status);
    AIRY_FREE(rx.buf);
    return rc;
}