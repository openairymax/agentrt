// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_exit.h
 * @brief airy_cli 进程退出码单一权威（枚举、值、文案由同一张表派生）。
 */

#ifndef AIRY_CLI_EXIT_H
#define AIRY_CLI_EXIT_H

#include <stddef.h>
#include <stdio.h>

#define CLI_EXIT_TABLE(X) \
    X(CLI_EXIT_OK, 0, "成功") \
    X(CLI_EXIT_RUN, 1, "运行失败") \
    X(CLI_EXIT_USAGE, 2, "用法错误") \
    X(CLI_EXIT_CONN, 3, "无法连接网关") \
    X(CLI_EXIT_PROTO, 4, "协议错误")

#define CLI_EXIT_ENUM(name, value, text) name = value,
typedef enum {
    CLI_EXIT_TABLE(CLI_EXIT_ENUM)
} cli_exit_code_t;
#undef CLI_EXIT_ENUM

static inline const char *cli_exit_doc(unsigned code)
{
    static const char *const names[] = {
#define CLI_EXIT_DOC_ITEM(name, value, text) text,
        CLI_EXIT_TABLE(CLI_EXIT_DOC_ITEM)
#undef CLI_EXIT_DOC_ITEM
    };

    if (code >= sizeof(names) / sizeof(names[0]))
        return "";
    return names[code];
}

/* 由同一张退出码表生成帮助文案（含 TUI 126 特殊码），仅首调拼装一次。 */
static inline const char *cli_exit_usage(void)
{
    static char doc[160];
    static const int codes[] = {
#define CLI_EXIT_USAGE_CODE(name, value, text) value,
        CLI_EXIT_TABLE(CLI_EXIT_USAGE_CODE)
#undef CLI_EXIT_USAGE_CODE
    };
    size_t off = 0;

    if (doc[0])
        return doc;
    off = (size_t)snprintf(doc, sizeof(doc), "退出码：");
    for (size_t i = 0; i < sizeof(codes) / sizeof(codes[0]); i++)
        off += (size_t)snprintf(doc + off, sizeof(doc) - off, "%s%d %s",
                                i ? "；" : "", codes[i],
                                cli_exit_doc((unsigned)codes[i]));
    (void)snprintf(doc + off, sizeof(doc) - off, "；126 TUI 不可用。");
    return doc;
}

#endif /* AIRY_CLI_EXIT_H */
