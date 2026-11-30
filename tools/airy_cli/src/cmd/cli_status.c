// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_status.c
 * @brief `airy_cli status [--json]`：安装完整性自证面。
 *
 * 0.1.21 P0-4：此前机器可读的完整性快照只在启动器 `airymaxrt status --json`
 * 里，`airy_cli` 本身无从自证——安装器/门禁若只装了 CLI（或只保留 CLI
 * 路径）就看不到「哪些守护件缺失、每个件的版本与 sha256」。本命令补齐
 * 同一证据面：
 *
 *   - binaries[]：bin 目录下每个文件的绝对路径、版本、实测 sha256、字节数；
 *   - missing[]：六个核心件中缺席的名字；
 *   - 任一核心件缺失或不可读 → 退出码 1（缺件不是告警，是失败）。
 *
 * sha256 取当前文件实测值（不是清单登记值），因此就地覆盖式升级把两个
 * 发布混进同一目录时，这里能直接看到文件差异。纯本地只读，不触网关。
 */

#include "cli_internal.h"
#include "compat.h"
#include "airy_dirent.h"

#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define STATUS_BIN_MAX 64

static const char *const k_core_bins[] = {
    "airy_cli", "gateway_d", "llm_d", "think_d", "agent_d", "tool_d",
};

/* ---- SHA-256（FIPS 180-4，文件实测值；无外部加密库依赖） ---- */

typedef struct {
    uint32_t h[8];
    uint64_t len;
    unsigned char buf[64];
    size_t n;
} sha256_ctx_t;

static const uint32_t k_sha256_k[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u,
    0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u, 0xe49b69c1u, 0xefbe4786u,
    0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
    0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u, 0xa2bfe8a1u, 0xa81a664bu,
    0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au,
    0x5b9cca4fu, 0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
};

static uint32_t rotr32(uint32_t x, uint32_t n)
{
    return (x >> n) | (x << (32 - n));
}

static void sha256_block(sha256_ctx_t *c, const unsigned char *p)
{
    uint32_t w[64];
    uint32_t a, b, cc, d, e, f, g, hh;
    int i;

    for (i = 0; i < 16; i++) {
        w[i] = ((uint32_t)p[i * 4] << 24) | ((uint32_t)p[i * 4 + 1] << 16) |
               ((uint32_t)p[i * 4 + 2] << 8) | (uint32_t)p[i * 4 + 3];
    }
    for (i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = c->h[0];
    b = c->h[1];
    cc = c->h[2];
    d = c->h[3];
    e = c->h[4];
    f = c->h[5];
    g = c->h[6];
    hh = c->h[7];
    for (i = 0; i < 64; i++) {
        uint32_t s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ (~e & g);
        uint32_t t1 = hh + s1 + ch + k_sha256_k[i] + w[i];
        uint32_t s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & cc) ^ (b & cc);
        uint32_t t2 = s0 + maj;

        hh = g;
        g = f;
        f = e;
        e = d + t1;
        d = cc;
        cc = b;
        b = a;
        a = t1 + t2;
    }
    c->h[0] += a;
    c->h[1] += b;
    c->h[2] += cc;
    c->h[3] += d;
    c->h[4] += e;
    c->h[5] += f;
    c->h[6] += g;
    c->h[7] += hh;
}

static void sha256_init(sha256_ctx_t *c)
{
    c->h[0] = 0x6a09e667u;
    c->h[1] = 0xbb67ae85u;
    c->h[2] = 0x3c6ef372u;
    c->h[3] = 0xa54ff53au;
    c->h[4] = 0x510e527fu;
    c->h[5] = 0x9b05688cu;
    c->h[6] = 0x1f83d9abu;
    c->h[7] = 0x5be0cd19u;
    c->len = 0;
    c->n = 0;
}

static void sha256_update(sha256_ctx_t *c, const unsigned char *p, size_t n)
{
    c->len += (uint64_t)n * 8u;
    while (n > 0) {
        size_t take = 64 - c->n;
        if (take > n)
            take = n;
        AIRY_MEMCPY(c->buf + c->n, p, take);
        c->n += take;
        p += take;
        n -= take;
        if (c->n == 64) {
            sha256_block(c, c->buf);
            c->n = 0;
        }
    }
}

static void sha256_final(sha256_ctx_t *c, unsigned char out[32])
{
    unsigned char pad[72];
    size_t padlen;
    uint64_t bits = c->len;
    int i;

    pad[0] = 0x80;
    padlen = (c->n < 56) ? (56 - c->n) : (120 - c->n);
    AIRY_MEMSET(pad + 1, 0, padlen - 1);    for (i = 0; i < 8; i++)
        pad[padlen + (size_t)i] = (unsigned char)(bits >> (56 - 8 * i));
    sha256_update(c, pad, padlen + 8);
    c->len -= (uint64_t)(padlen + 8) * 8u; /* final 之后 len 无意义，仅保持自洽 */
    for (i = 0; i < 8; i++) {
        out[i * 4] = (unsigned char)(c->h[i] >> 24);
        out[i * 4 + 1] = (unsigned char)(c->h[i] >> 16);
        out[i * 4 + 2] = (unsigned char)(c->h[i] >> 8);
        out[i * 4 + 3] = (unsigned char)c->h[i];
    }
}

/* 实测文件 sha256；成功返回 0 并写 64 位小写十六进制串，失败返回 -1。 */
static int file_sha256(const char *path, char out[65], long long *size)
{
    FILE *fp = fopen(path, "rb");
    sha256_ctx_t c;
    unsigned char buf[8192];
    unsigned char dig[32];
    long long total = 0;
    size_t n;
    int i;

    if (!fp)
        return -1;
    sha256_init(&c);
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) {
        sha256_update(&c, buf, n);
        total += (long long)n;
    }
    if (ferror(fp)) {
        fclose(fp);
        return -1;
    }
    fclose(fp);
    sha256_final(&c, dig);
    for (i = 0; i < 32; i++)
        snprintf(out + (size_t)i * 2, 3, "%02x", dig[i]);
    out[64] = '\0';
    if (size)
        *size = total;
    return 0;
}

/* ---- status 命令 ---- */

/* 发布版本：安装态 install.env 优先，解包即用态回落构建期 VERSION 注入值。
 * 注意：这是本次发布的统一版本，不代表每个二进制各自的构建版本。 */
static void status_version(const char *home, char *out, size_t cap)
{
    char envf[AIRY_PATH_MAX * 2];

    snprintf(out, cap, "%s", AIRY_CLI_VERSION);
    snprintf(envf, sizeof(envf), "%s%cinstall.env", home, AIRY_PATH_SEP);
    FILE *fp = fopen(envf, "rb");
    if (!fp)
        return;
    char line[512];
    while (fgets(line, sizeof(line), fp)) {
        if (strncmp(line, "AIRY_VERSION=", 13) == 0) {
            char *v = line + 13;
            char *nl = strpbrk(v, "\r\n");
            if (nl)
                *nl = '\0';
            if (v[0])
                snprintf(out, cap, "%s", v);
            break;
        }
    }
    fclose(fp);
}

typedef struct {
    char name[128];
    char path[AIRY_PATH_MAX * 2];
    char sha[65];
    long long size;
} status_bin_t;

/* 各二进制自身的构建版本：仅 CLI 在编译期可知；其余无法静态获知，
 * 返回 0，调用方改用统一的 release 字段，避免把发布版本伪装成各自版本。 */
static int bin_own_version(const char *name, char *out, size_t cap)
{
    if (strcmp(name, "airy_cli") == 0) {
        snprintf(out, cap, "%s", AIRY_CLI_VERSION);
        return 1;
    }
    return 0;
}

static int cmp_bin(const void *a, const void *b)
{
    return strcmp(((const status_bin_t *)a)->name, ((const status_bin_t *)b)->name);
}

static int parse_status_args(int argc, char *argv[], int *json)
{
    for (int i = 0; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            *json = 1;
            continue;
        }
        cli_outf("airy_cli: status 不认识参数 %s\n", argv[i]);
        return -1;
    }
    return 0;
}

/* 扫描 bin 目录，只收“可读文件”为二进制（目录/不可读项跳过）。 */
static void collect_bins(const airy_paths_view_t *v, status_bin_t *bins, size_t *nbin)
{
    DIR *dir = opendir(v->bin);
    if (!dir)
        return;
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL && *nbin < STATUS_BIN_MAX) {
        status_bin_t *b;
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0)
            continue;
        b = &bins[*nbin];
        snprintf(b->path, sizeof(b->path), "%s%c%s", v->bin, AIRY_PATH_SEP, ent->d_name);
        if (file_sha256(b->path, b->sha, &b->size) != 0)
            continue;
        snprintf(b->name, sizeof(b->name), "%s", ent->d_name);
        (*nbin)++;
    }
    closedir(dir);
    qsort(bins, *nbin, sizeof(bins[0]), cmp_bin);
}

static int bin_found(const status_bin_t *bins, size_t nbin, const char *name)
{
    for (size_t j = 0; j < nbin; j++) {
        if (strcmp(bins[j].name, name) == 0)
            return 1;
    }
    return 0;
}

static int count_missing(const status_bin_t *bins, size_t nbin)
{
    int missing = 0;
    for (size_t i = 0; i < AIRY_ARRAY_SIZE(k_core_bins); i++) {
        if (!bin_found(bins, nbin, k_core_bins[i]))
            missing++;
    }
    return missing;
}

static void emit_json_status(const airy_paths_view_t *v, const char *version,
                             const status_bin_t *bins, size_t nbin, int ok)
{
    char esc[AIRY_PATH_MAX * 2 + 8];
    int first = 1;

    cli_outf("{\"ok\":%s,\"version\":\"", ok ? "true" : "false");
    cli_json_esc(esc, sizeof(esc), version);
    cli_outf("%s\",\"home\":\"", esc);
    cli_json_esc(esc, sizeof(esc), v->home);
    cli_outf("%s\",\"bin\":\"", esc);
    cli_json_esc(esc, sizeof(esc), v->bin);
    cli_outf("%s\",\"binaries\":[", esc);
    for (size_t i = 0; i < nbin; i++) {
        char own[64];
        cli_outf("%s{\"name\":\"", i ? "," : "");
        cli_json_esc(esc, sizeof(esc), bins[i].name);
        cli_outf("%s\",\"path\":\"", esc);
        cli_json_esc(esc, sizeof(esc), bins[i].path);
        cli_outf("%s\",\"version\":", esc);
        if (bin_own_version(bins[i].name, own, sizeof(own))) {
            cli_json_esc(esc, sizeof(esc), own);
            cli_outf("\"%s\"", esc);
        } else {
            cli_outf("null");
        }
        cli_outf(",\"release\":\"");
        cli_json_esc(esc, sizeof(esc), version);
        cli_outf("%s\",\"size\":%lld,\"sha256\":\"%s\"}", esc, bins[i].size, bins[i].sha);
    }
    cli_outf("],\"missing\":[");
    for (size_t i = 0; i < AIRY_ARRAY_SIZE(k_core_bins); i++) {
        if (bin_found(bins, nbin, k_core_bins[i]))
            continue;
        cli_outf("%s\"%s\"", first ? "" : ",", k_core_bins[i]);
        first = 0;
    }
    cli_outf("]}\n");
}

static void emit_text_status(const airy_paths_view_t *v, const char *version,
                             const status_bin_t *bins, size_t nbin, int ok)
{
    cli_outf("airy_cli status: %s\n", ok ? "ok" : "INCOMPLETE");
    cli_outf("  release  %s\n", version);
    cli_outf("  home     %s\n", v->home);
    cli_outf("  bin      %s（%zu 个文件）\n", v->bin, nbin);
    for (size_t i = 0; i < nbin; i++) {
        char own[64];
        const char *bv = bin_own_version(bins[i].name, own, sizeof(own)) ? own : "-";
        cli_outf("    %-16s %-10s %10lld  %s\n", bins[i].name, bv, bins[i].size, bins[i].sha);
    }
    if (ok)
        return;
    cli_outf("  missing:");
    for (size_t i = 0; i < AIRY_ARRAY_SIZE(k_core_bins); i++) {
        if (!bin_found(bins, nbin, k_core_bins[i]))
            cli_outf(" %s", k_core_bins[i]);
    }
    cli_outf("\n");
}

int cli_cmd_status(int argc, char *argv[])
{
    int json = g_cli_json_mode;
    airy_paths_view_t v;
    char version[64];
    status_bin_t *bins;
    size_t nbin = 0;
    int ok;

    if (parse_status_args(argc, argv, &json) != 0)
        return 2;
    if (airy_paths_query(&v) != AIRY_SUCCESS) {
        cli_outf("airy_cli: 路径解析失败\n");
        return 2;
    }
    status_version(v.home, version, sizeof(version));

    bins = (status_bin_t *)AIRY_CALLOC(STATUS_BIN_MAX, sizeof(*bins));
    if (!bins) {
        cli_outf("airy_cli: 内存不足\n");
        return 2;
    }
    collect_bins(&v, bins, &nbin);
    ok = (count_missing(bins, nbin) == 0);

    if (json)
        emit_json_status(&v, version, bins, nbin, ok);
    else
        emit_text_status(&v, version, bins, nbin, ok);

    AIRY_FREE(bins);
    return ok ? 0 : 1;
}
