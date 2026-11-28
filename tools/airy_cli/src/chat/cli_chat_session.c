// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_chat_session.c
 * @brief --continue / --resume 会话恢复视图：读 mem.recent 装配 g_history_*。
 *
 * 会话权威在 mem_d（经 gateway 只读转发 mem.recent），本层只在启动时做一次
 * 装配，前端不落任何本地会话状态，与 agentrt-tui --resume 同源同契约。记录
 * 还原规则与 Rust 侧 split_cli_turn / hydrate 逐字对偶：metadata.role 存在
 * 则按该角色单条还原（仅 user/assistant 入会话历史，其余跳过）；否则按 CLI
 * 整轮线格式（CLI_TURN_*，见 cli_internal.h）拆成 user/assistant 两条。
 *
 * 装配结果直接写 g_history_*：cli_chat.c 每轮请求按序回灌历史（0.1.18 B4 起
 * 不含 reasoning）、cli_tui.c 退出全屏时按同一数组重建三区，main.c 状态行按
 * 同一计数显示轮数——故此处一次装配即全链路生效，无需任何渲染/请求层改动。
 */

#include "cli_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#include <process.h>
#define CLI_GETPID() ((unsigned)_getpid())
#else
#include <unistd.h>
#define CLI_GETPID() ((unsigned)getpid())
#endif

#ifdef AIRY_HAS_CJSON
#include "cli_gw_json.h"

#define CLI_SESSION_GW_TIMEOUT_MS 6000
/* 探测窗口：只用于发现"最近一条 CLI 记录"的会话标识，不用于装配正文。 */
#define CLI_SESSION_PROBE 32

/* 本进程会话标识。首次使用时按时间 + pid 生成，之后稳定；--continue 探测到
 * 上次 CLI 会话后改写为同一标识，使续写轮次落回原会话而不是新建一支。 */
static char g_cli_conv[40];

const char *cli_session_conv(void)
{
    if (!g_cli_conv[0]) {
        snprintf(g_cli_conv, sizeof(g_cli_conv), "sess_%08lx%04x", (unsigned long)time(NULL),
                 CLI_GETPID() & 0xFFFFu);
    }
    return g_cli_conv;
}

/* 装配上限：cli_history_capacity() 是消息条数预算，一条记录最多展开为
 * user + assistant 两条，故记录数取预算的一半，恰好不触发 FIFO 成对丢弃。 */
static size_t cli_session_records_want(void)
{
    size_t want = cli_history_capacity() / 2;
    if (want == 0)
        want = 1;
    if (want > CLI_HISTORY_MAX_MSGS / 2)
        want = CLI_HISTORY_MAX_MSGS / 2;
    return want;
}

static int cli_session_blank(const char *s)
{
    for (; *s; s++) {
        if (*s != ' ' && *s != '\t' && *s != '\n' && *s != '\r')
            return 0;
    }
    return 1;
}

/* CLI 整轮记录拆分：三条分支与 Rust 侧 split_cli_turn 对偶（前缀缺失 →
 * 原样 user 单条；有前缀无回复分隔 → 仅用户侧 user 单条；正常 → user +
 * assistant 两条）。0.1.18 B4：CLI_TURN_REASON_SEP 段只读——仅用于从旧记录
 * 正文中剥离思考链（拆除结果丢弃，不回灌），避免历史推理原文经 system 段
 * 再次进入请求上下文（§12.4 步 4）。 */
static void cli_session_add_turn(const char *data)
{
    if (strncmp(data, CLI_TURN_USER_PREFIX, CLI_TURN_USER_PREFIX_LEN) != 0) {
        cli_history_add("user", data, NULL);
        return;
    }
    const char *rest = data + CLI_TURN_USER_PREFIX_LEN;
    const char *sep = strstr(rest, CLI_TURN_AGENT_SEP);
    if (!sep) {
        cli_history_add("user", rest, NULL);
        return;
    }

    char *user = AIRY_STRNDUP(rest, (size_t)(sep - rest));
    const char *reply_part = sep + CLI_TURN_AGENT_SEP_LEN;
    const char *rsep = strstr(reply_part, CLI_TURN_REASON_SEP);
    char *reply = rsep ? AIRY_STRNDUP(reply_part, (size_t)(rsep - reply_part))
                       : AIRY_STRDUP(reply_part);

    if (user && reply) {
        cli_history_add("user", user, NULL);
        cli_history_add("assistant", reply, NULL);
    }
    AIRY_FREE(user);
    AIRY_FREE(reply);
}

/* metadata 在 mem.recent 契约中是字符串形态的 stored JSON，亦容忍对象形态。
 * 返回解析后的对象；*owned 表示调用方需 cJSON_Delete。 */
static cJSON *cli_session_md(cJSON *item, int *owned)
{
    *owned = 0;
    cJSON *mdj = cJSON_GetObjectItem(item, "metadata");
    if (cJSON_IsString(mdj) && mdj->valuestring) {
        cJSON *md = cJSON_Parse(mdj->valuestring);
        *owned = md != NULL;
        return md;
    }
    return cJSON_IsObject(mdj) ? mdj : NULL;
}

/* 会话归属判定：source=="cli" 是硬前提（TUI/外部记录不进 CLI 恢复视图）；
 * 记录带 conv 时按采纳的会话标识精确隔离，无 conv 的旧记录保留——升级前
 * 写入的会话不能被丢弃。mem_d 作用域查询已按 conv 过滤，此处为第二道闸。 */
static int cli_session_owned(cJSON *md)
{
    if (!md)
        return 0;
    cJSON *src = cJSON_GetObjectItem(md, "source");
    if (!cJSON_IsString(src) || !src->valuestring || strcmp(src->valuestring, "cli") != 0)
        return 0;
    cJSON *cv = cJSON_GetObjectItem(md, "conv");
    if (g_cli_conv[0] && cJSON_IsString(cv) && cv->valuestring)
        return strcmp(cv->valuestring, g_cli_conv) == 0;
    return 1;
}

/* metadata.role；无该字段或类型不符返回 NULL。 */
static const char *cli_session_meta_role(cJSON *md)
{
    cJSON *rj = cJSON_GetObjectItem(md, "role");
    return (cJSON_IsString(rj) && rj->valuestring) ? rj->valuestring : NULL;
}

/* 轮次标注链：写入侧在 metadata.tags 标注 turn:N，恢复时回填计数，
 * 使 --continue 后的续写轮次与历史单调衔接。 */
static void cli_session_meta_turn(cJSON *md)
{
    cJSON *tags = cJSON_GetObjectItem(md, "tags");
    if (!cJSON_IsString(tags) || !tags->valuestring)
        return;
    const char *t = strstr(tags->valuestring, "turn:");
    if (t)
        cli_chat_mem_turn_note(strtoul(t + 5, NULL, 10));
}

/* 单条记录还原。无 metadata / 无法解析即按 CLI 整轮线格式拆分。 */
static void cli_session_add_record(cJSON *item)
{
    cJSON *dataj = cJSON_GetObjectItem(item, "data");
    if (!cJSON_IsString(dataj) || !dataj->valuestring || cli_session_blank(dataj->valuestring))
        return;
    const char *data = dataj->valuestring;

    int md_owned = 0;
    cJSON *md = cli_session_md(item, &md_owned);
    if (!cli_session_owned(md)) {
        if (md_owned)
            cJSON_Delete(md);
        return;
    }

    const char *role = NULL;
    if (md) {
        role = cli_session_meta_role(md);
        /* metadata.reasoning 有意不读：0.1.18 B4 禁止恢复时回灌思考链
         * （§12.4 步 4）。旧记录中该字段仍存在，忽略即可。 */
        cli_session_meta_turn(md);
    }

    if (role) {
        if (strcmp(role, "user") == 0 || strcmp(role, "assistant") == 0)
            cli_history_add(role, data, NULL);
    } else {
        cli_session_add_turn(data);
    }

    if (md_owned)
        cJSON_Delete(md);
}

/* 采纳最近一条 CLI 记录的 conv：--continue 应续写上次 CLI 会话，而不是每次
 * 新建会话把历史劈成两支。只认 source=="cli" 且带 conv 的新记录，TUI 写入
 * 不参与。探测窗口有界（CLI_SESSION_PROBE），代价可忽略。 */
static int cli_session_adopt(cJSON *records)
{
    int n = cJSON_IsArray(records) ? cJSON_GetArraySize(records) : 0;
    for (int i = 0; i < n; i++) {
        int owned = 0;
        cJSON *md = cli_session_md(cJSON_GetArrayItem(records, i), &owned);
        int hit = 0;
        if (md) {
            cJSON *src = cJSON_GetObjectItem(md, "source");
            cJSON *cv = cJSON_GetObjectItem(md, "conv");
            if (cJSON_IsString(src) && src->valuestring &&
                strcmp(src->valuestring, "cli") == 0 && cJSON_IsString(cv) &&
                cv->valuestring && strncmp(cv->valuestring, "sess_", 5) == 0) {
                snprintf(g_cli_conv, sizeof(g_cli_conv), "%s", cv->valuestring);
                hit = 1;
            }
        }
        if (owned)
            cJSON_Delete(md);
        if (hit)
            return 1;
    }
    return 0;
}

static cJSON *cli_session_fetch(size_t limit, const char *conv, int *rc_out)
{
    cJSON *params = cJSON_CreateObject();
    if (!params) {
        *rc_out = AIRY_ERR_OUT_OF_MEMORY;
        return NULL;
    }
    cJSON_AddNumberToObject(params, "limit", (double)limit);
    if (conv)
        cJSON_AddStringToObject(params, "conv", conv);
    cJSON *root = NULL;
    *rc_out = cli_gw_json("mem.recent", params, CLI_SESSION_GW_TIMEOUT_MS, &root);
    return *rc_out == 0 ? root : NULL;
}

void cli_session_restore(void)
{
    int rc = 0;
    cJSON *probe = cli_session_fetch(CLI_SESSION_PROBE, NULL, &rc);
    if (!probe) {
        cli_print_line("Sub session Agent",
                       rc == AIRY_ERR_PROTOCOL ? "会话恢复失败：mem.recent 响应无法解析"
                                               : "会话恢复失败：记忆服务不可达（mem.recent）");
        return;
    }
    int adopted = cli_session_adopt(cJSON_GetObjectItem(probe, "records"));
    cJSON_Delete(probe);

    /* 采纳到会话标识就走 mem_d 侧过滤；没有标识（全为旧记录）则取全局
     * 最近记录，由 cli_session_owned 按 source=cli 客户端过滤。 */
    cJSON *root = cli_session_fetch(cli_session_records_want(), adopted ? g_cli_conv : NULL, &rc);
    if (!root) {
        cli_print_line("Sub session Agent",
                       rc == AIRY_ERR_PROTOCOL ? "会话恢复失败：mem.recent 响应无法解析"
                                               : "会话恢复失败：记忆服务不可达（mem.recent）");
        return;
    }

    /* 权威返回新→旧（mem_d 倒序遍历记录表），倒序回放即得旧→新，与 TUI
     * 恢复顺序一致；同一秒内的多轮因倒序回放亦回到写入先后。 */
    cJSON *records = cJSON_GetObjectItem(root, "records");
    int n = cJSON_IsArray(records) ? cJSON_GetArraySize(records) : 0;
    for (int i = n - 1; i >= 0; i--)
        cli_session_add_record(cJSON_GetArrayItem(records, i));
    cJSON_Delete(root);

    /* 状态提示属 STATUS 面：-p 模式静默（cli_print_status 收口模式分流） */
    if (g_history_count == 0) {
        cli_print_status("Sub session Agent",
                         "无历史会话可恢复（mem.recent 为空）");
        return;
    }
    char msg[96];
    snprintf(msg, sizeof(msg), "已恢复上次会话（%zu 条历史），继续对话或发送新消息",
             g_history_count);
    cli_print_status("Sub session Agent", msg);
}

void cli_session_rebind(void)
{
    /* mem_d 持久化在重启后仍持有完整记录，直接重放会与既有历史重复；
     * 先清空再按权威视图重装，等价于一次干净的 --resume。 */
    cli_history_clear();
    cli_session_restore();
}

#endif /* AIRY_HAS_CJSON */
