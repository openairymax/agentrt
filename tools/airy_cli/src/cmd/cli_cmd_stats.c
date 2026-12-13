// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_cmd_stats.c
 * @brief /stats 命令面：mem / llm / think 的分层视图与原始 JSON 回退。
 *
 * 自 airy_cli_cmd_system.c 拆出（0.1.21 G24）：渲染全部依赖 cJSON，
 * 与共享 daemon 表只读相交（容量口径取 cli_daemons_count 契约，
 * CLI_DAEMONS_COUNT 宏仅定义方可用）。命令契约见 include/daemon_cmds.h。
 */

#include "daemon_cmds.h"
#include "airy_cli_cmd_internal.h"
#include "airy_memory.h"
#include "cli_gw.h"
#include "cli_render.h"

#include <stdio.h>
#include <string.h>


#ifdef AIRY_HAS_CJSON
/* 语义缓存一行统计 + 零命中告警。 */
static void mem_stats_cache(const char *ns, const cJSON *cache)
{
    char line[200];
    const cJSON *e = cJSON_GetObjectItem(cache, "entries");
    const cJSON *h = cJSON_GetObjectItem(cache, "hits");
    const cJSON *m = cJSON_GetObjectItem(cache, "misses");
    const cJSON *r = cJSON_GetObjectItem(cache, "hit_rate");
    const cJSON *v = cJSON_GetObjectItem(cache, "evictions");
    const cJSON *s = cJSON_GetObjectItem(cache, "state");
    /* 三态（D-4）：disabled/empty/active；hit_rate 仅在有查询样本时呈现，
     * 未启用时固定 unavailable，避免 -1 被误读为零命中。 */
    char rate[16];
    if (cJSON_IsNumber(r) && r->valuedouble >= 0.0)
        snprintf(rate, sizeof(rate), "%.1f%%", r->valuedouble * 100.0);
    else
        snprintf(rate, sizeof(rate), "unavailable");
    snprintf(line, sizeof(line),
             "semantic cache: state=%s entries=%d hits=%d misses=%d hit_rate=%s evictions=%d",
             cJSON_IsString(s) ? s->valuestring : "unknown", e ? e->valueint : 0,
             h ? h->valueint : 0, m ? m->valueint : 0, rate, v ? v->valueint : 0);
    cli_sub_print(0, ns, line);
    if (cJSON_IsTrue(cJSON_GetObjectItem(cache, "enabled")) &&
        (!h || h->valueint == 0) && m && m->valueint > 0)
        cli_sub_print(0, ns, "WARN: semantic cache 已启用但有查询零命中，缓存未生效");
}

/* mem_d 统计含语义缓存命中率与上下文台账两层子对象，默认视图下拆行可读渲染；
 * --print / --json 仍输出原始 JSON 供脚本消费。 */
static void cli_mem_stats_show(const char *ns, const char *json)
{
    cJSON *root = cJSON_Parse(json);
    if (!root) {
        cli_sub_print(0, ns, json);
        return;
    }

    char line[200];
    const cJSON *records = cJSON_GetObjectItem(root, "records");
    const cJSON *max_records = cJSON_GetObjectItem(root, "max_records");
    if (cJSON_IsNumber(records)) {
        snprintf(line, sizeof(line), "records %d / %d",
                 records->valueint, cJSON_IsNumber(max_records) ? max_records->valueint : 0);
        cli_sub_print(0, ns, line);
    }

    const cJSON *cache = cJSON_GetObjectItem(root, "cache");
    if (cJSON_IsObject(cache))
        mem_stats_cache(ns, cache);

    const cJSON *ledger = cJSON_GetObjectItem(root, "ledger");
    if (cJSON_IsObject(ledger)) {
        const cJSON *s = cJSON_GetObjectItem(ledger, "sessions");
        const cJSON *e = cJSON_GetObjectItem(ledger, "entries");
        const cJSON *t = cJSON_GetObjectItem(ledger, "total_tokens");
        snprintf(line, sizeof(line), "ledger: sessions=%d entries=%d total_tokens=%d",
                 s ? s->valueint : 0, e ? e->valueint : 0, t ? t->valueint : 0);
        cli_sub_print(0, ns, line);
    }

    cJSON_Delete(root);
}

/* llm_d 统计含进程内缓存命中率与逐模型 token/成本累计。 */
static void cli_llm_stats_show(const char *ns, const char *json)
{
    cJSON *root = cJSON_Parse(json);
    if (!root) {
        cli_sub_print(0, ns, json);
        return;
    }

    char line[200];
    const cJSON *size = cJSON_GetObjectItem(root, "llm_cache_size");
    const cJSON *cap = cJSON_GetObjectItem(root, "llm_cache_capacity");
    const cJSON *h = cJSON_GetObjectItem(root, "llm_cache_hits");
    const cJSON *m = cJSON_GetObjectItem(root, "llm_cache_misses");
    const cJSON *r = cJSON_GetObjectItem(root, "llm_cache_hit_rate");
    if (size || h) {
        snprintf(line, sizeof(line),
                 "llm cache: size=%d/%d hits=%d misses=%d hit_rate=%.1f%%",
                 size ? size->valueint : 0, cap ? cap->valueint : 0, h ? h->valueint : 0,
                 m ? m->valueint : 0, r ? r->valuedouble * 100.0 : 0.0);
        cli_sub_print(0, ns, line);
    }

    const cJSON *cost = cJSON_GetObjectItem(root, "cost");
    const cJSON *models = cJSON_IsObject(cost) ? cJSON_GetObjectItem(cost, "models") : NULL;
    if (cJSON_IsArray(models)) {
        cJSON *entry = NULL;
        cJSON_ArrayForEach(entry, models) {
            const cJSON *name = cJSON_GetObjectItem(entry, "model");
            const cJSON *in = cJSON_GetObjectItem(entry, "prompt_tokens");
            const cJSON *out = cJSON_GetObjectItem(entry, "completion_tokens");
            const cJSON *usd = cJSON_GetObjectItem(entry, "cost_usd");
            snprintf(line, sizeof(line), "usage %s: in=%d out=%d cost=$%.6f",
                     cJSON_IsString(name) ? name->valuestring : "?", in ? in->valueint : 0,
                     out ? out->valueint : 0, usd ? usd->valuedouble : 0.0);
            cli_sub_print(0, ns, line);
        }
    }

    cJSON_Delete(root);
}

/* think_d 推理语言网关统计：Tokenizer 特征校准状态与逐模型语言画像。
 * 默认视图拆分呈现校准漂移；--print / --json 输出原始 JSON。 */
static void cli_lang_stats_show(const char *ns, const char *json)
{
    cJSON *root = cJSON_Parse(json);
    if (!root) {
        cli_sub_print(0, ns, json);
        return;
    }

    char line[200];
    const cJSON *pc = cJSON_GetObjectItem(root, "process_count");
    const cJSON *cc = cJSON_GetObjectItem(root, "calibrate_count");
    const cJSON *dd = cJSON_GetObjectItem(root, "drift_detected");
    const cJSON *ri = cJSON_GetObjectItem(root, "recalibrate_interval");
    snprintf(line, sizeof(line), "lang gateway: process=%d calibrate=%d drift=%d interval=%d",
             pc ? pc->valueint : 0, cc ? cc->valueint : 0,
             dd ? dd->valueint : 0, ri ? ri->valueint : 0);
    cli_sub_print(0, ns, line);

    const cJSON *profiles = cJSON_GetObjectItem(root, "profiles");
    if (cJSON_IsArray(profiles)) {
        cJSON *p = NULL;
        cJSON_ArrayForEach(p, profiles) {
            const cJSON *mid = cJSON_GetObjectItem(p, "model_id");
            const cJSON *fam = cJSON_GetObjectItem(p, "family");
            const cJSON *nl = cJSON_GetObjectItem(p, "native_lang");
            const cJSON *ratio = cJSON_GetObjectItem(p, "lang_ratio");
            const cJSON *conf = cJSON_GetObjectItem(p, "lang_confidence");
            snprintf(line, sizeof(line),
                     "profile %s: family=%s native=%s ratio=%.3f conf=%.3f",
                     cJSON_IsString(mid) ? mid->valuestring : "?",
                     cJSON_IsString(fam) ? fam->valuestring : "?",
                     cJSON_IsString(nl) ? nl->valuestring : "?",
                     ratio ? ratio->valuedouble : 0.0,
                     conf ? conf->valuedouble : 0.0);
            cli_sub_print(0, ns, line);
        }
    }

    cJSON_Delete(root);
}
#endif /* AIRY_HAS_CJSON */

static void cli_stats_print(const char *ns, const char *method)
{
    if (strcmp(ns, "lang") == 0) {
#ifdef AIRY_HAS_CJSON
        if (!g_cli_print_mode && !g_cli_json_mode) {
            char *result = NULL;
            if (cli_gw_call("think.lang_stats", NULL, CLI_RPC_TIMEOUT_MS, &result) == 0 &&
                result) {
                cli_lang_stats_show(ns, result);
                AIRY_FREE(result);
                return;
            }
            AIRY_FREE(result);
        }
#endif
        cli_rpc_print("think", "lang_stats", NULL);
        return;
    }
#ifdef AIRY_HAS_CJSON
    if (!g_cli_print_mode && !g_cli_json_mode &&
        (strcmp(ns, "mem") == 0 || strcmp(ns, "llm") == 0)) {
        char method_buf[32];
        snprintf(method_buf, sizeof(method_buf), "%s.get_stats", ns);
        char *result = NULL;
        if (cli_gw_call(method_buf, NULL, CLI_RPC_TIMEOUT_MS, &result) == 0 && result) {
            if (strcmp(ns, "mem") == 0)
                cli_mem_stats_show(ns, result);
            else
                cli_llm_stats_show(ns, result);
            AIRY_FREE(result);
            return;
        }
        AIRY_FREE(result);
    }
#endif
    cli_rpc_print(ns, method, NULL);
}

int cmd_stats(const char *arg, void *ctx)
{
    (void)ctx;
    if (arg && arg[0]) cli_stats_print(arg, "get_stats");
    /* CLI_DAEMONS_COUNT 是定义方的私有 sizeof 宏，跨 TU 取容量走契约函数 */
    else { for (size_t i = 0; i < cli_daemons_count(); i++) cli_stats_print(CLI_DAEMONS[i].ns, "get_stats"); }
    return 0;
}
