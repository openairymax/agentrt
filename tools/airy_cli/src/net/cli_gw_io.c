/* SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd. */
/* SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 */

/**
 * @file cli_gw_io.c
 * @brief 网关客户端传输层：建连与请求报文搬运（socket 级动作）。
 *
 * 分层（0.1.21 G24 拆分）：cli_gw.c 保留端点解析、响应接收与一次交换的
 * 编排；本文件只负责「建连 / 请求头构造与发送 / 关连接」这三件 socket
 * 级动作。D-15 的四个薄面（cli_gw_conn_open / cli_gw_req_build /
 * cli_gw_req_send / cli_gw_conn_close）与 cli_gw.c、cli_gw_sse.c 共用
 * include/cli_gw_int.h 这一契约面，报文构造只有本文件一份实现。
 */

#include "airy_memory.h"
#include "cli_gw_int.h"

#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

/* ── 底层 socket 连接（带超时）────────────────────────────────────── */

#ifdef _WIN32
/* 非阻塞 connect 后等待可写并校验 SO_ERROR；0=连通。 */
static int gw_win_wait(SOCKET s, int timeout_ms)
{
    fd_set wf;
    FD_ZERO(&wf);
    FD_SET(s, &wf);
    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (long)(timeout_ms % 1000) * 1000L;
    if (select(0, NULL, &wf, NULL, &tv) <= 0)
        return -1;
    int soerr = 0;
    int slen = sizeof(soerr);
    getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&soerr, &slen);
    return soerr == 0 ? 0 : -1;
}
#else
/* 恢复阻塞模式（F_GETFL 失败时不动 flags，避免破坏 fd 标志位）。 */
static void gw_posix_block(int s)
{
    int fl = fcntl(s, F_GETFL, 0);
    if (fl >= 0)
        (void)fcntl(s, F_SETFL, fl & ~O_NONBLOCK);
}

/* 非阻塞 connect 后 poll 等待可写并校验 SO_ERROR；0=连通。 */
static int gw_posix_wait(int s, int timeout_ms)
{
    struct pollfd pfd;
    pfd.fd = s;
    pfd.events = POLLOUT;
    pfd.revents = 0;
    if (poll(&pfd, 1, timeout_ms) <= 0)
        return -1;
    int soerr = 0;
    socklen_t slen = sizeof(soerr);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, &soerr, &slen) != 0 || soerr != 0)
        return -1;
    return 0;
}
#endif

static int cli_gw_connect(const char *host, int port, int timeout_ms)
{
#ifdef _WIN32
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0)
        return -1;
    SOCKET s = socket(AF_INET, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) {
        WSACleanup();
        return -1;
    }
    u_long nb = 1;
    ioctlsocket(s, FIONBIO, &nb);
    struct sockaddr_in sa;
    __builtin_memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((unsigned short)port);
    if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) {
        closesocket(s);
        WSACleanup();
        return -1;
    }
    if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) == 0)
        return (int)s;
    if (gw_win_wait(s, timeout_ms) == 0)
        return (int)s;
    closesocket(s);
    WSACleanup();
    return -1;
#else
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0)
        return -1;
    /* P2-2：F_GETFL 失败时 flags=-1，F_SETFL 会破坏 fd 标志位 */
    int flags = fcntl(s, F_GETFL, 0);
    if (flags >= 0)
        (void)fcntl(s, F_SETFL, flags | O_NONBLOCK);
    struct sockaddr_in sa;
    __builtin_memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((unsigned short)port);
    if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) {
        close(s);
        return -1;
    }
    if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) == 0) {
        gw_posix_block(s);
        return s;
    }
    if (errno == EINPROGRESS && gw_posix_wait(s, timeout_ms) == 0) {
        gw_posix_block(s);
        return s;
    }
    close(s);
    return -1;
#endif
}

/* 构造 HTTP/1.1 请求头（含 Content-Length）。返回头部字节数，超长返回 -1。 */
static int gw_build_req(const char *method, const char *host, int port,
                        const char *path, const char *body, char *req, size_t reqsz)
{
    int reqn = snprintf(req, reqsz,
                        "%s %s HTTP/1.1\r\n"
                        "Host: %s:%d\r\n"
                        "Content-Type: application/json\r\n"
                        "Content-Length: %zu\r\n"
                        "Connection: close\r\n"
                        "Accept: text/event-stream\r\n"
                        "\r\n",
                        method, path, host, port, body ? strlen(body) : 0);

    /* P2: snprintf 返回的是应写长度；超出栈缓冲即表示头部已被截断。 */
    if (reqn < 0 || (size_t)reqn >= reqsz) {
        fprintf(stderr, "cli_gw: request header too long (path/host)\n");
        return -1;
    }
    return reqn;
}

/* 发送请求头 + body（body 可为 NULL）；未发完即判传输失败。 */
static int gw_send_req(int fd, const char *req, size_t reqn, const char *body)
{
    size_t blen = body ? strlen(body) : 0;
    size_t to_send = reqn + blen;
    char *buf = (char *)AIRY_MALLOC(to_send + 1);
    size_t off = 0;

    if (!buf)
        return -1;
    __builtin_memcpy(buf, req, reqn);
    if (body)
        __builtin_memcpy(buf + reqn, body, blen);
    while (off < to_send) {
#ifdef _WIN32
        int n = send(fd, buf + off, (int)(to_send - off), 0);
#else
        ssize_t n = send(fd, buf + off, to_send - off, 0);
#endif
        if (n <= 0)
            break;
        off += (size_t)n;
    }
    AIRY_FREE(buf);
    return (off < to_send) ? -1 : 0;
}

/* 关闭连接（Winsock 腿需配平 WSAStartup）。 */
static void gw_close(int fd)
{
#ifdef _WIN32
    closesocket(fd);
    WSACleanup();
#else
    close(fd);
#endif
}

/* ── 流式接入薄面（0.1.21 D-15）────────────────────────────────────
 * gateway 的 /api/v1/agent/run/stream 是长连接逐行 SSE；RPC 层的一次性
 * exchange 语义不适用。这里把连接与请求搬运导出给 cli_gw.c 与
 * cli_gw_sse.c，报文构造只有本文件一份实现，不做任何复制。 */
int cli_gw_conn_open(const char *host, int port, int timeout_ms)
{
    return cli_gw_connect(host, port, timeout_ms);
}

int cli_gw_req_build(const char *method, const char *host, int port,
                     const char *path, const char *body, char *req, size_t reqsz)
{
    return gw_build_req(method, host, port, path, body, req, reqsz);
}

int cli_gw_req_send(int fd, const char *req, size_t reqn, const char *body)
{
    return gw_send_req(fd, req, reqn, body);
}

void cli_gw_conn_close(int fd)
{
    gw_close(fd);
}
