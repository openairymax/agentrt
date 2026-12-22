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
#include "airy_sha256.h"

#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define STATUS_BIN_MAX 64

static const char *const k_core_bins[] = {
    "airy_cli", "gateway_d", "llm_d", "think_d", "agent_d", "tool_d",
};

/* 实测文件 sha256；成功返回 0 并写 64 位小写十六进制串，失败返回 -1。
 * 摘要算法走 commons airy_sha256 机制件（0.1.21 门禁收敛，原内嵌副本删除）。 */
static int file_sha256(const char *path, char out[65], long long *size)
{
    FILE *fp = fopen(path, "rb");
    airy_sha_ctx_t c;
    unsigned char buf[8192];
    unsigned char dig[32];
    long long total = 0;
    size_t n;

    if (!fp)
        return -1;
    airy_sha_init(&c);
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) {
        airy_sha_update(&c, buf, n);
        total += (long long)n;
    }
    if (ferror(fp)) {
        fclose(fp);
        return -1;
    }
    fclose(fp);
    airy_sha_final(&c, dig);
    airy_hex_encode(dig, 32, out);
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
 * 返回 0，调用方显式标注 "-"（未知），不复用发布版本。 */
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
