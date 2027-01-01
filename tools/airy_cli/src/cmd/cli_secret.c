// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_secret.c
 * @brief 密钥掩码与 secrets.env 原子写入（0.1.21 B9-13/A-7）。
 *
 * 掩码规则与 desktop/TUI 同源：空值返回空串，≤8 字节返回 `***`，其余保留
 * `sk-` 前缀与末 4 位；写入采用 tmp + fsync + rename，Unix 权限 0600。
 */

#include "airy_cli_cmd_internal.h"
#include "platform_misc.h"

#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#if !defined(_WIN32)
#include <fcntl.h>
#include <unistd.h>
#else
#include <io.h>
#endif

void cli_secret_mask(const char *val, char *out, size_t cap)
{
    size_t len = val ? strlen(val) : 0;

    if (cap == 0)
        return;
    if (len == 0) {
        out[0] = '\0';
        return;
    }
    if (len <= 8) {
        snprintf(out, cap, "***");
        return;
    }
    if (strncmp(val, "sk-", 3) == 0)
        snprintf(out, cap, "sk-****%s", val + len - 4);
    else
        snprintf(out, cap, "****%s", val + len - 4);
}

static int secret_rewrite(FILE *rf, FILE *wf, const char *var, const char *key)
{
    char buf[1024];
    int hit = 0;

    while (fgets(buf, sizeof(buf), rf)) {
        char *p = buf;
        while (*p == ' ' || *p == '\t')
            p++;
        if (strncmp(p, var, strlen(var)) == 0 && p[strlen(var)] == '=') {
            fprintf(wf, "%s=%s\n", var, key);
            hit = 1;
        } else {
            fputs(buf, wf);
        }
    }
    return hit;
}

int airy_cli_secret_store(const char *path, const char *var, const char *key, int *replaced)
{
    char tmp[AIRY_PATH_MAX];
    FILE *rf = fopen(path, "r");
    int hit = 0;

    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *wf = cli_tmp_open(tmp);
    if (!wf) {
        if (rf)
            fclose(rf);
        return -1;
    }
    if (rf) {
        hit = secret_rewrite(rf, wf, var, key);
        fclose(rf);
    }
    if (!hit)
        fprintf(wf, "%s=%s\n", var, key);
    if (fflush(wf) != 0) {
        fclose(wf);
        remove(tmp);
        return -1;
    }
#if !defined(_WIN32)
    if (fsync(fileno(wf)) != 0) {
        fclose(wf);
        remove(tmp);
        return -1;
    }
#endif
    if (fclose(wf) != 0) {
        remove(tmp);
        return -1;
    }
#if defined(_WIN32)
    _chmod(tmp, _S_IREAD | _S_IWRITE);
#else
    chmod(tmp, 0600);
#endif
    if (airy_file_rename(tmp, path) != 0) {
        remove(tmp);
        return -1;
    }
    if (replaced)
        *replaced = hit;
    return 0;
}
