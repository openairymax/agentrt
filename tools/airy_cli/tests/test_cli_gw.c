// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file test_cli_gw.c
 * @brief cli_gw（统一网关客户端）端到端单测（0.1.16 审计 E2E）。
 *
 * 覆盖 CLI 组织面访问微核心服务的唯一合规通路：JSON-RPC over HTTP POST
 * → gateway。测试用本进程内 mock HTTP/1.1 服务端（AF_INET 127.0.0.1:0
 * 真实 socket，非桩函数）验证：
 *   - 端点发现：默认 127.0.0.1:AIRY_PORT_GATEWAY_HTTP（端口 SSoT）/
 *     AIRY_GATEWAY_URL 两形态（http://host:port 与裸 host:port）/
 *     运行时端口文件 $AIRY_HOME/run/gateway.port；
 *   - 调用往返：envelope（jsonrpc=2.0 / id=1 / method / params）逐字段
 *     抵达服务端，result 原文返回（OWNER AIRY_FREE）；
 *   - 失败分诊：JSON-RPC -32601 → "不支持该方法"；连接拒绝 → "网关不在线"；
 *     接收预算耗尽 → "响应超时"（与离线区分）；SIGINT → AIRY_ERR_CANCELED；
 *   - 可达性：/health body 含 "healthy" → 1，否则 0。
 *
 * @owner: team-B
 */

#include "cli_gw.h"
#include "cli_gw_int.h"

#include "airy_defaults.h"
#include "error_codes.h"
#include "platform.h"

#include <arpa/inet.h>
#include <cjson/cJSON.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

/* SIGINT 取消标志（main.c 拥有，cli_internal.h SSoT 声明 extern）：与
 * cli_gw.c 同域同约定，文件内 extern 引用；本目标刻意不链 coreloopthree，
 * 不 include cli_internal.h（其头森林需 corekern include 面）。 */
extern volatile sig_atomic_t g_cli_cancel;
/* C-10（0.1.21）：--verbose 开关（cli_test_globals.c 定义）。 */
extern int g_cli_verbose;

/* ── 极简测试框架 ─────────────────────────────────────────────────── */

static int g_tests_run = 0;
static int g_tests_passed = 0;

#define CHECK(cond, name)                                                                          \
    do {                                                                                           \
        g_tests_run++;                                                                             \
        if (cond) {                                                                                \
            printf("  [PASS] %s\n", name);                                                         \
            g_tests_passed++;                                                                      \
        } else {                                                                                   \
            printf("  [FAIL] %s (line %d)\n", name, __LINE__);                                     \
        }                                                                                          \
    } while (0)

/* ── mock HTTP/1.1 服务端 ─────────────────────────────────────────── */

#define MOCK_MODE_OK     0 /* POST / → result OK；/health → healthy:true */
#define MOCK_MODE_ERROR  1 /* POST / → JSON-RPC error -32601 */
#define MOCK_MODE_SILENT 2 /* 收完请求后保持静默，用于驱动客户端超时 */
#define MOCK_MODE_BADJSON 3 /* POST / → 响应体非合法 JSON */
#define MOCK_MODE_NORESULT 4 /* POST / → 合法 JSON 但既无 result 也无 error */
#define MOCK_MODE_503    5 /* POST / → 空体 503（daemon 重启窗口的网关应答） */
#define MOCK_MODE_SLOW   6 /* POST / → 延迟应答，驱动客户端续期轮询（T-19） */
#define MOCK_MODE_ERRDATA 7 /* POST / → -32603 + 归因 data（C-10） */

static int g_srv_fd = -1;
static int g_srv_port = 0;
static pthread_t g_srv_thr;
static _Atomic int g_stop = 0;
static _Atomic int g_mode = MOCK_MODE_OK;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_reqs = 0;
static char g_last_method[128] = "";
static char g_last_params[512] = "";
static char g_last_jsonrpc[16] = "";
static _Atomic int g_last_id = -1;
static char g_last_path[64] = "";

static void mock_reset(void)
{
    pthread_mutex_lock(&g_lock);
    g_reqs = 0;
    g_last_method[0] = '\0';
    g_last_params[0] = '\0';
    g_last_jsonrpc[0] = '\0';
    g_last_id = -1;
    g_last_path[0] = '\0';
    pthread_mutex_unlock(&g_lock);
}

static void mock_send(int fd, int status, const char *body)
{
    char hdr[256];
    int hn = snprintf(hdr, sizeof(hdr),
                      "HTTP/1.1 %d %s\r\n"
                      "Content-Type: application/json\r\n"
                      "Content-Length: %zu\r\n"
                      "Connection: close\r\n"
                      "\r\n",
                      status, status == 200 ? "OK" : "Error", strlen(body));
    (void)send(fd, hdr, (size_t)hn, MSG_NOSIGNAL);
    (void)send(fd, body, strlen(body), MSG_NOSIGNAL);
}

/* 追加读一段到 n 之后；缓冲区已满或对端结束返回 -1。 */
static ssize_t mock_more(int fd, char *buf, size_t cap, size_t *n)
{
    if (*n + 1 >= cap)
        return -1;
    ssize_t r = recv(fd, buf + *n, cap - *n - 1, 0);
    if (r <= 0)
        return -1;
    *n += (size_t)r;
    buf[*n] = '\0';
    return r;
}

/* 读满请求头与 Content-Length 声明的 body，返回 body 起点（body 为空时
 * 指向缓冲区当前结尾）；请求头不完整时返回 NULL。 */
static char *mock_recv(int fd, char *buf, size_t cap)
{
    size_t n = 0;
    char *he;
    size_t hlen;
    size_t clen = 0;

    while (mock_more(fd, buf, cap, &n) > 0) {
        if (strstr(buf, "\r\n\r\n"))
            break;
    }
    if (n == 0)
        return NULL;
    buf[n] = '\0';
    he = strstr(buf, "\r\n\r\n");
    if (!he)
        return NULL;
    hlen = (size_t)(he - buf) + 4;
    char *cl = strstr(buf, "Content-Length:");
    if (!cl)
        cl = strstr(buf, "content-length:");
    if (cl)
        clen = (size_t)strtoul(cl + 15, NULL, 10);
    /* 补齐 body 至声明长度（clen==0 时不得进入阻塞 recv） */
    while (n < hlen + clen && mock_more(fd, buf, cap, &n) > 0)
        ;
    return (buf + hlen < buf + n) ? (buf + hlen) : (buf + n);
}

/* 记录本次请求到全局观测面，返回当轮 mock 模式（锁内取值，与计数一致）。 */
static int mock_record(const char *path, const char *body)
{
    pthread_mutex_lock(&g_lock);
    g_reqs++;
    snprintf(g_last_path, sizeof(g_last_path), "%s", path);
    if (body && *body) {
        cJSON *root = cJSON_Parse(body);
        if (root) {
            cJSON *m = cJSON_GetObjectItem(root, "method");
            cJSON *id = cJSON_GetObjectItem(root, "id");
            cJSON *jr = cJSON_GetObjectItem(root, "jsonrpc");
            cJSON *p = cJSON_GetObjectItem(root, "params");
            if (cJSON_IsString(m))
                snprintf(g_last_method, sizeof(g_last_method), "%s", m->valuestring);
            if (cJSON_IsNumber(id))
                g_last_id = (int)id->valuedouble;
            if (cJSON_IsString(jr))
                snprintf(g_last_jsonrpc, sizeof(g_last_jsonrpc), "%s", jr->valuestring);
            if (p) {
                char *ps = cJSON_PrintUnformatted(p);
                if (ps) {
                    snprintf(g_last_params, sizeof(g_last_params), "%s", ps);
                    free(ps);
                }
            }
            cJSON_Delete(root);
        }
    }
    int mode = g_mode;
    pthread_mutex_unlock(&g_lock);
    return mode;
}

/* 固定形态故障应答表（mode → status/body）；命中即应答并返回 1。 */
static int mock_fail_mode(int fd, int mode)
{
    static const struct {
        int mode;
        int status;
        const char *body;
    } tbl[] = {
        {MOCK_MODE_ERROR, 200,
         "{\"jsonrpc\":\"2.0\",\"id\":1,"
         "\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}"},
        {MOCK_MODE_BADJSON, 200, "<html>gateway panic</html>"},
        {MOCK_MODE_NORESULT, 200, "{\"jsonrpc\":\"2.0\",\"id\":1}"},
        {MOCK_MODE_503, 503, ""}, /* daemon 重启窗口：网关返回空体 503 */
        {MOCK_MODE_ERRDATA, 200,
         "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,"
         "\"message\":\"Think process failed\",\"data\":{\"degraded\":true,"
         "\"stage\":7,\"grad_rounds\":4,\"grad_rejections\":3,"
         "\"affected_node\":\"n7\",\"err_detail\":\"loop: no progress\","
         "\"stats\":{\"err_code\":-110}}}}"},
    };

    for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
        if (tbl[i].mode != mode)
            continue;
        mock_send(fd, tbl[i].status, tbl[i].body);
        return 1;
    }
    return 0;
}

/* 静默模式：保持静默直至对端关闭，而非固定睡一段时间。mock 服务端单线程
 * 串行 accept，固定睡眠会把下一个用例的连接挡在 backlog 里，续期用例的
 * 应答因此被前一用例的残睡推迟（1200ms 预算对 ~1100ms 应答仅剩 100ms
 * 余量，macOS 实测超时）。客户端预算耗尽即关连接，这里等到 EOF 即收，
 * 上限 3s 防止夹具自身挂死。 */
static void mock_silent(int fd)
{
    char tmp[256];
    int waited = 0;

    while (waited < 3000) {
        struct pollfd p = { fd, POLLIN, 0 };
        int pr = poll(&p, 1, 100);

        if (pr > 0 && recv(fd, tmp, sizeof(tmp), 0) <= 0)
            return;
        waited += 100;
    }
}

static void mock_handle(int fd)
{
    char buf[8192];
    char method[8] = "";
    char path[64] = "";
    char *body = mock_recv(fd, buf, sizeof(buf));

    if (!body)
        return;
    (void)sscanf(buf, "%7s %63s HTTP/1.1", method, path);
    int mode = mock_record(path, body);

    /* /health 按真实网关契约：仅 GET 返回 200 healthy，其他方法 404
     * -32601（方法契约锁进 mock，防止探针方法回归）。 */
    if (strcmp(path, "/health") == 0) {
        if (strcmp(method, "GET") == 0)
            mock_send(fd, 200, "{\"status\":\"healthy\",\"version\":\"0.1.16\"}");
        else
            mock_send(fd, 404, "{\"jsonrpc\":\"2.0\",\"id\":null,"
                               "\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
        return;
    }
    if (mode == MOCK_MODE_SILENT) {
        mock_silent(fd);
        return;
    }
    if (mode == MOCK_MODE_SLOW) {
        airy_sleep_ms(700); /* 延迟应答：单量子预算内等不到，需续期才收得到 */
        mock_send(fd, 200, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"slow\":true}}");
        return;
    }
    if (mock_fail_mode(fd, mode))
        return;

    char resp[512];
    snprintf(resp, sizeof(resp),
             "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":true,\"method\":\"%s\"}}",
             g_last_method);
    mock_send(fd, 200, resp);
}

static void *mock_thread(void *arg)
{
    (void)arg;
    while (!g_stop) {
        struct sockaddr_in cli;
        socklen_t clen = sizeof(cli);
        int fd = accept(g_srv_fd, (struct sockaddr *)&cli, &clen);
        if (fd < 0) {
            if (g_stop)
                break;
            continue;
        }
        if (g_stop) {
            /* mock_stop() 的自连接唤醒连接：不为它服务，直接收线程 */
            close(fd);
            break;
        }
        mock_handle(fd);
        close(fd);
    }
    return NULL;
}

static int mock_start(void)
{
    g_srv_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (g_srv_fd < 0)
        return -1;
    int one = 1;
    (void)setsockopt(g_srv_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0; /* 由内核分配，避免 ctest -j 并行端口冲突 */
    if (bind(g_srv_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0)
        return -1;
    socklen_t alen = sizeof(addr);
    if (getsockname(g_srv_fd, (struct sockaddr *)&addr, &alen) != 0)
        return -1;
    g_srv_port = ntohs(addr.sin_port);
    if (listen(g_srv_fd, 8) != 0)
        return -1;
    if (pthread_create(&g_srv_thr, NULL, mock_thread, NULL) != 0)
        return -1;
    return 0;
}

static void mock_stop(void)
{
    g_stop = 1;
    /* 唤醒阻塞在 accept() 的 mock 线程：shutdown() 对监听套接字在 Linux 上
     * 可唤醒 accept()，但 macOS/BSD 语义下返回 ENOTCONN 且不唤醒（0.1.16
     * macos cli_gw_e2e 超时实证：pthread_join 永久阻塞至 ctest 240s 掐断）。
     * 改用自连接——向本服务端口发起一次连接使 accept() 返回，线程见 g_stop
     * 即收（见 mock_thread），跨平台行为一致，不依赖平台 socket 细节。 */
    if (g_srv_fd >= 0) {
        int w = socket(AF_INET, SOCK_STREAM, 0);
        if (w >= 0) {
            struct sockaddr_in a;
            memset(&a, 0, sizeof(a));
            a.sin_family = AF_INET;
            a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            a.sin_port = htons((unsigned short)g_srv_port);
            (void)connect(w, (struct sockaddr *)&a, sizeof(a));
            close(w);
        }
    }
    pthread_join(g_srv_thr, NULL);
    if (g_srv_fd >= 0) {
        close(g_srv_fd);
        g_srv_fd = -1;
    }
}

/* ── 辅助 ─────────────────────────────────────────────────────────── */

static void set_url_port(int port)
{
    char url[64];
    snprintf(url, sizeof(url), "http://127.0.0.1:%d", port);
    setenv("AIRY_GATEWAY_URL", url, 1);
}

/* ── 用例 1-5：端点发现 ───────────────────────────────────────────── */

static void test_endpoint_default(const char *tmpdir)
{
    unsetenv("AIRY_GATEWAY_URL");
    setenv("AIRY_HOME", tmpdir, 1); /* 目录内无 run/gateway.port → 回落默认 */
    char host[128];
    int port = 0;
    cli_gw_endpoint(host, sizeof(host), &port);
    CHECK(strcmp(host, "127.0.0.1") == 0, "endpoint_default host=127.0.0.1");
    CHECK(port == AIRY_PORT_GATEWAY_HTTP, "endpoint_default port=SSoT");
}

static void test_endpoint_url_http_prefix(void)
{
    setenv("AIRY_GATEWAY_URL", "http://127.0.0.1:18099", 1);
    char host[128];
    int port = 0;
    cli_gw_endpoint(host, sizeof(host), &port);
    CHECK(strcmp(host, "127.0.0.1") == 0, "endpoint_url(http://) host");
    CHECK(port == 18099, "endpoint_url(http://) port=18099");
}

static void test_endpoint_url_bare(void)
{
    setenv("AIRY_GATEWAY_URL", "10.0.0.5:18098", 1);
    char host[128];
    int port = 0;
    cli_gw_endpoint(host, sizeof(host), &port);
    CHECK(strcmp(host, "10.0.0.5") == 0, "endpoint_url(bare) host");
    CHECK(port == 18098, "endpoint_url(bare) port=18098");
}

static void test_endpoint_runtime_port(const char *tmpdir)
{
    unsetenv("AIRY_GATEWAY_URL");
    setenv("AIRY_HOME", tmpdir, 1);
    char path[512];
    snprintf(path, sizeof(path), "%s/run/gateway.port", tmpdir);
    FILE *fp = fopen(path, "w");
    if (fp) {
        fputs("18091\n", fp);
        fclose(fp);
    } else {
        CHECK(0, "endpoint_runtime_port write gateway.port");
        return;
    }
    char host[128];
    int port = 0;
    cli_gw_endpoint(host, sizeof(host), &port);
    CHECK(strcmp(host, "127.0.0.1") == 0, "endpoint_runtime host");
    CHECK(port == 18091, "endpoint_runtime port=18091");
}

static void test_endpoint_runtime_port_invalid(const char *tmpdir)
{
    unsetenv("AIRY_GATEWAY_URL");
    setenv("AIRY_HOME", tmpdir, 1);
    char path[512];
    snprintf(path, sizeof(path), "%s/run/gateway.port", tmpdir);
    FILE *fp = fopen(path, "w");
    if (fp) {
        fputs("abc\n", fp);
        fclose(fp);
    } else {
        CHECK(0, "endpoint_runtime_invalid write gateway.port");
        return;
    }
    char host[128];
    int port = 0;
    cli_gw_endpoint(host, sizeof(host), &port);
    CHECK(port == AIRY_PORT_GATEWAY_HTTP, "endpoint_runtime invalid -> SSoT");
}

/* ── 用例 6-10：调用往返与失败分诊 ────────────────────────────────── */

static void test_call_ok_roundtrip(void)
{
    mock_reset();
    g_mode = MOCK_MODE_OK;
    set_url_port(g_srv_port);
    char *out = NULL;
    int rc = cli_gw_call("echo", "{\"a\":1}", 3000, &out);
    CHECK(rc == 0, "call_ok rc==0");
    CHECK(out != NULL, "call_ok out!=NULL");
    /* envelope 逐字段抵达服务端 */
    CHECK(strcmp(g_last_method, "echo") == 0, "call_ok server saw method=echo");
    CHECK(g_last_id == 1, "call_ok server saw id=1");
    CHECK(strcmp(g_last_jsonrpc, "2.0") == 0, "call_ok server saw jsonrpc=2.0");
    CHECK(strcmp(g_last_params, "{\"a\":1}") == 0, "call_ok server saw params echoed");
    CHECK(strcmp(g_last_path, "/") == 0, "call_ok path=/");
    /* result 原文 */
    if (out) {
        cJSON *root = cJSON_Parse(out);
        cJSON *echo = root ? cJSON_GetObjectItem(root, "echo") : NULL;
        cJSON *m = root ? cJSON_GetObjectItem(root, "method") : NULL;
        CHECK(echo && cJSON_IsTrue(echo), "call_ok result.echo==true");
        CHECK(m && cJSON_IsString(m) && strcmp(m->valuestring, "echo") == 0,
              "call_ok result.method==echo");
        if (root)
            cJSON_Delete(root);
        free(out); /* cli_gw_call 契约：OWNER AIRY_FREE */
    }
    g_mode = MOCK_MODE_OK;
}

static void test_call_error_32601(void)
{
    mock_reset();
    g_mode = MOCK_MODE_ERROR;
    set_url_port(g_srv_port);
    char *out = NULL;
    int rc = cli_gw_call("no.such.method", "{}", 3000, &out);
    CHECK(rc == AIRY_ERR_NOT_SUPPORTED, "call_error_32601 rc==AIRY_ERR_NOT_SUPPORTED");
    CHECK(out == NULL, "call_error_32601 out==NULL");
    CHECK(strstr(cli_gw_last_err(), "不支持该方法") != NULL,
          "call_error_32601 err mentions 不支持该方法");
    g_mode = MOCK_MODE_OK;
}

static void test_call_badjson(void)
{
    mock_reset();
    g_mode = MOCK_MODE_BADJSON;
    set_url_port(g_srv_port);
    char *out = NULL;
    int rc = cli_gw_call("echo", "{}", 3000, &out);
    CHECK(rc == AIRY_ERR_PROTOCOL, "call_badjson rc==AIRY_ERR_PROTOCOL");
    CHECK(out == NULL, "call_badjson out==NULL");
    CHECK(strstr(cli_gw_last_err(), "不是合法 JSON") != NULL,
          "call_badjson err mentions 不是合法 JSON");
    g_mode = MOCK_MODE_OK;
}

static void test_call_noresult(void)
{
    mock_reset();
    g_mode = MOCK_MODE_NORESULT;
    set_url_port(g_srv_port);
    char *out = NULL;
    int rc = cli_gw_call("echo", "{}", 3000, &out);
    CHECK(rc == AIRY_ERR_PROTOCOL, "call_noresult rc==AIRY_ERR_PROTOCOL");
    CHECK(out == NULL, "call_noresult out==NULL");
    CHECK(strstr(cli_gw_last_err(), "缺少 result") != NULL,
          "call_noresult err mentions 缺少 result");
    g_mode = MOCK_MODE_OK;
}

static void test_call_upstream_503(void)
{
    mock_reset();
    g_mode = MOCK_MODE_503;
    set_url_port(g_srv_port);
    char *out = NULL;
    int rc = cli_gw_call("mem.health_check", "{}", 3000, &out);
    CHECK(rc == AIRY_ERR_SVC_NOT_READY, "call_503 rc==AIRY_ERR_SVC_NOT_READY");
    CHECK(out == NULL, "call_503 out==NULL");
    CHECK(strstr(cli_gw_last_err(), "HTTP 503") != NULL, "call_503 err mentions HTTP 503");
    /* 空体 503 不得降级为"响应不是合法 JSON"（N4 根因） */
    CHECK(strstr(cli_gw_last_err(), "不是合法 JSON") == NULL, "call_503 not misreported as bad json");
    g_mode = MOCK_MODE_OK;
}

static void test_call_offline(void)
{
    setenv("AIRY_GATEWAY_URL", "http://127.0.0.1:1", 1); /* 1 端口不可达 */
    char *out = NULL;
    int rc = cli_gw_call("echo", "{}", 1000, &out);
    CHECK(rc == AIRY_ERR_SYS_SOCKET, "call_offline rc==AIRY_ERR_SYS_SOCKET");
    CHECK(out == NULL, "call_offline out==NULL");
    CHECK(strstr(cli_gw_last_err(), "网关不在线") != NULL, "call_offline err mentions 网关不在线");
}

static void test_call_timeout(void)
{
    mock_reset();
    g_mode = MOCK_MODE_SILENT;
    set_url_port(g_srv_port);
    char *out = NULL;
    int rc = cli_gw_call("slow.method", "{}", 400, &out);
    CHECK(rc == AIRY_ERR_TIMEOUT, "call_timeout rc==AIRY_ERR_TIMEOUT");
    CHECK(out == NULL, "call_timeout out==NULL");
    CHECK(strstr(cli_gw_last_err(), "响应超时") != NULL, "call_timeout err mentions 响应超时");
    /* 超时 ≠ 离线：文案不得误报"网关不在线" */
    CHECK(strstr(cli_gw_last_err(), "网关不在线") == NULL, "call_timeout not misreported offline");
    g_mode = MOCK_MODE_OK;
}

/* T-19 续期轮询：响应慢于单量子但落在续期总预算内 → 成功；续期耗尽 →
 * 超时。定长等待的缺陷形态（长管线被客户端预算斩首）由此用例锁死。 */
static void test_call_renewal(void)
{
    mock_reset();
    g_mode = MOCK_MODE_SLOW;
    set_url_port(g_srv_port);
    char *out = NULL;
    /* 量子 300ms × (1+3) = 1200ms 总预算 > 700ms 延迟 → 续期等到响应 */
    int rc = cli_gw_call_q("slow.pipe", "{}", 300, 3, &out);
    CHECK(rc == 0, "call_renewal rc==0 within renewed budget");
    CHECK(out != NULL, "call_renewal out!=NULL");
    free(out);
    /* 量子 300ms × (1+1) = 600ms 总预算 < 700ms 延迟 → 续期耗尽超时 */
    out = NULL;
    rc = cli_gw_call_q("slow.pipe", "{}", 300, 1, &out);
    CHECK(rc == AIRY_ERR_TIMEOUT, "call_renewal_exhausted rc==AIRY_ERR_TIMEOUT");
    CHECK(out == NULL, "call_renewal_exhausted out==NULL");
    g_mode = MOCK_MODE_OK;
}

static void test_call_canceled(void)
{
    mock_reset();
    g_mode = MOCK_MODE_OK;
    set_url_port(g_srv_port);
    g_cli_cancel = 1; /* 模拟 SIGINT 已置位 */
    char *out = NULL;
    int rc = cli_gw_call("echo", "{}", 3000, &out);
    g_cli_cancel = 0;
    CHECK(rc == AIRY_ERR_CANCELED, "call_canceled rc==AIRY_ERR_CANCELED");
    CHECK(out == NULL, "call_canceled out==NULL");
}

/* ── 用例 13-15：C-10 失败归因与错误码透传 ───────────────────────── */

/* 四类失败的单行归因必须两两可区分，且原始 err_code 不被 -32603 覆盖。 */
static void test_fail_line_kinds(void)
{
    static const struct {
        const char *name;
        const char *data;
        int err;
        const char *needle;
    } cases[] = {
        { "schema",
          "{\"stage\":4,\"grad_rounds\":1,\"grad_rejections\":0,\"affected_node\":\"\","
          "\"err_detail\":\"gen: inputs: missing\",\"stats\":{\"err_code\":-22}}",
          -22, "gen" },
        { "arbiter",
          "{\"stage\":6,\"grad_rounds\":2,\"grad_rejections\":1,\"affected_node\":\"n2\","
          "\"err_detail\":\"unusable: err=-5\",\"stats\":{\"err_code\":-5}}",
          -5, "arbiter" },
        { "loop",
          "{\"stage\":7,\"grad_rounds\":4,\"grad_rejections\":3,\"affected_node\":\"n7\","
          "\"err_detail\":\"loop: no progress\",\"stats\":{\"err_code\":-110}}",
          -110, "loop" },
        { "llm",
          "{\"stage\":2,\"grad_rounds\":0,\"grad_rejections\":0,\"affected_node\":\"\","
          "\"err_detail\":\"llm: err=-111\",\"stats\":{\"err_code\":-111}}",
          -111, "llm" },
    };
    char lines[4][320];
    size_t n = sizeof(cases) / sizeof(cases[0]);
    for (size_t i = 0; i < n; i++) {
        lines[i][0] = '\0';
        int rc = cli_gw_fail_line(cases[i].data, lines[i], sizeof(lines[i]));
        CHECK(rc == cases[i].err, "fail_line keeps daemon err_code");
        CHECK(strstr(lines[i], cases[i].needle) != NULL, "fail_line names the failing stage");
        CHECK(strstr(lines[i], "stats") == NULL, "fail_line is one line without raw json");
    }
    for (size_t i = 0; i < n; i++) {
        for (size_t j = i + 1; j < n; j++)
            CHECK(strcmp(lines[i], lines[j]) != 0, "fail_line kinds are distinguishable");
    }
    /* 无归因 data：空串 + 0，调用方回退网关文案 */
    char none[64] = "x";
    CHECK(cli_gw_fail_line("{}", none, sizeof(none)) == 0, "fail_line empty data returns 0");
    CHECK(none[0] == '\0', "fail_line empty data yields empty line");
    CHECK(cli_gw_fail_line(NULL, none, sizeof(none)) == 0, "fail_line null data returns 0");
}

/* D-10（0.1.21）：结构化失败载荷（failure 平铺在 error.data 根）四类归因
 * 两两可区分；预算/影响节点/下一步都可读；未知原因原样透出，不被吞。 */
static void test_fail_line_structured(void)
{
    static const struct {
        const char *data;
        int err;
        const char *needle;
    } cases[] = {
        { "{\"origin\":\"agent_d\",\"code\":-110,\"reason\":\"budget_exhausted\","
          "\"retryable\":false,\"budget_used\":8,\"budget_total\":8,"
          "\"affected_node\":\"n3\",\"next_action\":\"resume\"}",
          -110, "轮次预算耗尽" },
        { "{\"origin\":\"agent_d\",\"code\":-5,\"reason\":\"tool_fuse\","
          "\"retryable\":true,\"next_action\":\"retry\"}",
          -5, "工具连续失败已熔断" },
        { "{\"origin\":\"agent_d\",\"code\":-13,\"reason\":\"approval_denied\","
          "\"retryable\":false,\"next_action\":\"inspect\"}",
          -13, "操作未获审批" },
        { "{\"origin\":\"agent_d\",\"code\":-111,\"reason\":\"provider_unreachable\","
          "\"retryable\":true,\"next_action\":\"retry\"}",
          -111, "模型服务不可达" },
    };
    char lines[4][320];
    size_t n = sizeof(cases) / sizeof(cases[0]);
    for (size_t i = 0; i < n; i++) {
        lines[i][0] = '\0';
        int rc = cli_gw_fail_line(cases[i].data, lines[i], sizeof(lines[i]));
        CHECK(rc == cases[i].err, "structured fail keeps daemon code");
        CHECK(strstr(lines[i], cases[i].needle) != NULL, "structured fail names the reason");
        CHECK(strstr(lines[i], "下一步") != NULL, "structured fail states next action");
    }
    CHECK(strstr(lines[0], "预算 8/8") != NULL, "budget shown as used/total");
    CHECK(strstr(lines[0], "影响节点 n3") != NULL, "affected node shown");
    CHECK(strstr(lines[0], "continue") != NULL, "resume maps to continue hint");
    CHECK(strstr(lines[1], "原样重试") != NULL, "retry maps to retry hint");
    for (size_t i = 0; i < n; i++) {
        for (size_t j = i + 1; j < n; j++)
            CHECK(strcmp(lines[i], lines[j]) != 0, "structured reasons are distinguishable");
    }

    /* 新原因上线：CLI 不认识也必须原样透出，不能退化成空话 */
    char fut[320] = "";
    int rc = cli_gw_fail_line("{\"reason\":\"future_reason\",\"code\":-1}", fut, sizeof(fut));
    CHECK(rc == -1, "unknown reason keeps code");
    CHECK(strstr(fut, "future_reason") != NULL, "unknown reason passes through verbatim");

    /* 长详情 + 小输出缓冲：截断必须安全收口，不能越界写栈。 */
    char tiny[48];
    const char *long_data =
        "{\"code\":-111,\"reason\":\"provider_error\",\"budget_used\":1,"
        "\"budget_total\":4,\"affected_node\":\"llm_d\",\"next_action\":\"adjust\","
        "\"detail\":\"upstream provider returned 401 with a very long diagnostic "
        "message that exceeds the caller output buffer by a wide margin 0123456789"
        "012345678901234567890123456789012345678901234567890123456789\"}";
    rc = cli_gw_fail_line(long_data, tiny, sizeof(tiny));
    CHECK(rc == -111, "truncated fail keeps daemon code");
    CHECK(tiny[0] != '\0' && strlen(tiny) < sizeof(tiny), "truncated fail stays bounded");
}

/* -32603 包装码下的端到端：错误码保真 + 默认一行 + --verbose 附原始 data。 */
static void test_call_errdata(void)
{
    mock_reset();
    g_mode = MOCK_MODE_ERRDATA;
    set_url_port(g_srv_port);
    g_cli_verbose = 0;
    char *out = NULL;
    int rc = cli_gw_call("think.process", "{}", 3000, &out);
    CHECK(rc == -110, "call_errdata keeps daemon err_code (-110)");
    CHECK(out == NULL, "call_errdata out==NULL");
    CHECK(strstr(cli_gw_last_err(), "失败于 loop") != NULL, "call_errdata line names loop");
    CHECK(strstr(cli_gw_last_err(), "节点 n7") != NULL, "call_errdata line names affected node");
    CHECK(strstr(cli_gw_last_err(), "原始错误 data") == NULL,
          "call_errdata default hides raw data");

    mock_reset();
    g_cli_verbose = 1;
    out = NULL;
    rc = cli_gw_call("think.process", "{}", 3000, &out);
    CHECK(rc == -110, "call_errdata verbose keeps err_code");
    CHECK(strstr(cli_gw_last_err(), "原始错误 data") != NULL,
          "call_errdata verbose appends raw data");
    g_cli_verbose = 0;
    g_mode = MOCK_MODE_OK;
}

/* ── 用例 11-12：/health 可达性 ───────────────────────────────────── */

static void test_health_online(void)
{
    mock_reset();
    g_mode = MOCK_MODE_OK;
    set_url_port(g_srv_port);
    int h = cli_gw_health(2000);
    CHECK(h == 1, "health_online == 1");
    CHECK(strcmp(g_last_path, "/health") == 0, "health_online path=/health");
}

static void test_health_offline(void)
{
    setenv("AIRY_GATEWAY_URL", "http://127.0.0.1:1", 1);
    int h = cli_gw_health(500);
    CHECK(h == 0, "health_offline == 0");
}

int main(void)
{
    printf("=== airy_cli cli_gw (gateway client) E2E Tests ===\n\n");

    /* 隔离的工作目录：供运行时端口文件用例写入 */
    char tmpdir[256];
    snprintf(tmpdir, sizeof(tmpdir), "/tmp/airy_cli_gw_e2e_%d", (int)getpid());
    (void)mkdir(tmpdir, 0700);
    char runsub[320];
    snprintf(runsub, sizeof(runsub), "%s/run", tmpdir);
    (void)mkdir(runsub, 0700);

    test_endpoint_default(tmpdir);
    test_endpoint_url_http_prefix();
    test_endpoint_url_bare();
    test_endpoint_runtime_port(tmpdir);
    test_endpoint_runtime_port_invalid(tmpdir);

    if (mock_start() != 0) {
        fprintf(stderr, "FAILED: mock server start\n");
        return 1;
    }

    test_call_ok_roundtrip();
    test_call_error_32601();
    test_call_badjson();
    test_call_noresult();
    test_call_upstream_503();
    test_call_offline();
    test_call_timeout();
    test_call_renewal();
    test_call_canceled();
    test_fail_line_kinds();
    test_fail_line_structured();
    test_call_errdata();
    test_health_online();
    test_health_offline();

    mock_stop();
    unsetenv("AIRY_GATEWAY_URL");
    unsetenv("AIRY_HOME");

    printf("\n%d/%d passed\n", g_tests_passed, g_tests_run);
    if (g_tests_passed != g_tests_run) {
        fprintf(stderr, "FAILED: %d/%d tests passed\n", g_tests_passed, g_tests_run);
        return 1;
    }
    return 0;
}
