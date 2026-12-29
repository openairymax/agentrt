/* SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd. */
/* SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 */

/**
 * @file cli_gw_fail.c
 * @brief 网关失败载荷的可读化：结构化 reason 与旧式 stage 两条渲染路径。
 *
 * 分层（0.1.21）：cli_gw_rpc.c 负责信封构造 / result 提取 / 失败分派，
 * 本文件只把 error.data 翻译成「失败原因 + 下一步」或「失败于哪一环」，
 * 不改码、不推断（D-10：daemon 是唯一判据出处）。对外唯一入口
 * cli_gw_fail_line，契约在 include/cli_gw_int.h。
 */

#include "airy_run_stream.h" /* D-10：失败载荷键名唯一权威 */
#include "cli_gw_int.h"

#include <cjson/cJSON.h>

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

/* C-10（0.1.21）：stage 数字的中文呈现位。daemon 的 error.data 只带
 * grad_stage_e 数字与 err_detail，翻译放呈现层，不回头改协议。 */
static const char *const g_gw_stage_name[] = {
    "none", "input", "llm", "channel", "gen", "verify", "arbiter", "loop",
};

/* D-10（0.1.21）：失败语义中文呈现。daemon 已是唯一判据出处，CLI 只翻译，
 * 不改码、不推断；未知值原样透出，便于新原因上线后立即可见。 */
static const char *cli_fail_reason_name(const char *r)
{
    static const struct {
        const char *key;
        const char *name;
    } names[] = {
        {"budget_exhausted", "轮次预算耗尽"},
        {"tool_fuse", "工具连续失败已熔断"},
        {"approval_denied", "操作未获审批"},
        {"empty_result", "模型返回空结果"},
        {"provider_unreachable", "模型服务不可达"},
        {"provider_error", "模型服务调用失败"},
        {"config_missing", "未配置可用模型"},
        {"criteria_unmet", "完成判据未通过"},
        {"verifier_unavailable", "判据复核不可用"},
        {"agent_error", "执行失败"},
    };
    for (size_t i = 0; r && i < sizeof(names) / sizeof(names[0]); i++) {
        if (strcmp(r, names[i].key) == 0)
            return names[i].name;
    }
    return r;
}

/* 下一步动作 → 中文提示。配置类失败给出具体修复方向，不笼统「人工排查」。 */
static const char *cli_fail_hint(const char *act, const char *reason)
{
    if (strcmp(act, AIRY_RS_NEXT_RETRY) == 0)
        return "可原样重试";
    if (strcmp(act, AIRY_RS_NEXT_RESUME) == 0)
        return "请用 continue 续跑，不要原样重发";
    if (strcmp(act, AIRY_RS_NEXT_ADJUST) == 0)
        return "按判据逐项修复产物后重新提交";
    if (reason && strcmp(reason, AIRY_RS_REASON_CONFIG) == 0)
        return "请配置模型（运行 airymaxrt setup 或 /apikey）后重试";
    if (reason && strcmp(reason, AIRY_RS_REASON_PROVIDER_ERR) == 0)
        return "请检查模型配置与 API Key（运行 airymaxrt setup 更新）后重试";
    return "人工排查后再试";
}

/* 数值键取值：缺失或非数值返回 0（不写 *v）。 */
static int cj_num(const cJSON *o, double *v)
{
    if (!o || !cJSON_IsNumber(o))
        return 0;
    *v = o->valuedouble;
    return 1;
}

/* 字符串键取值：缺失或非字符串按空串（调用方无需再判 NULL）。 */
static const char *cj_str(const cJSON *o)
{
    return (o && cJSON_IsString(o)) ? o->valuestring : "";
}

/* 追加一段格式化文本；截断后返回 cap 作为哨兵，后续追加不再写栈。 */
static size_t fail_append(char *out, size_t cap, size_t off, const char *fmt, ...)
{
    va_list ap;
    int n;

    if (off >= cap)
        return cap;
    va_start(ap, fmt);
    n = vsnprintf(out + off, cap - off, fmt, ap);
    va_end(ap);
    if (n < 0)
        return off;
    if ((size_t)n >= cap - off)
        return cap;
    return off + (size_t)n;
}

/* 预算只在确有上限（total>0）时展示：0 表示不设上限。 */
static size_t fail_budget(char *out, size_t cap, size_t off, const cJSON *used,
                          const cJSON *total)
{
    double u = 0, t = 0;
    if (off >= cap || !cj_num(used, &u) || !cj_num(total, &t) || t <= 0)
        return off;
    return fail_append(out, cap, off, "（预算 %d/%d）", (int)u, (int)t);
}

/* D-10：失败载荷 → 一行原因 + 一行下一步。返回原始 error code 供退出码使用。 */
static int cli_fail_render(const cJSON *root, char *out, size_t cap)
{
    cJSON *code = cJSON_GetObjectItem(root, AIRY_RS_K_CODE);
    const char *r = cj_str(cJSON_GetObjectItem(root, AIRY_RS_K_REASON));
    const char *n = cj_str(cJSON_GetObjectItem(root, AIRY_RS_K_NODE));
    const char *act = cj_str(cJSON_GetObjectItem(root, AIRY_RS_K_NEXT_ACTION));
    const char *d = cj_str(cJSON_GetObjectItem(root, AIRY_RS_K_DETAIL));
    int err = cJSON_IsNumber(code) ? (int)code->valuedouble : 0;
    size_t off = fail_append(out, cap, 0, "失败原因：%s", cli_fail_reason_name(r));
    if (off >= cap)
        return err;
    off = fail_budget(out, cap, off, cJSON_GetObjectItem(root, AIRY_RS_K_BUDGET_USED),
                      cJSON_GetObjectItem(root, AIRY_RS_K_BUDGET_TOTAL));
    if (n[0])
        off = fail_append(out, cap, off, "；影响节点 %s", n);
    if (d[0])
        off = fail_append(out, cap, off, "；详情：%s", d);
    fail_append(out, cap, off, "；下一步：%s", cli_fail_hint(act, r));
    return err;
}

/* 旧式（无 reason 的结构化载荷）失败字段：一次取全，渲染与判空分治。 */
typedef struct {
    int stage;
    int err;
    unsigned rounds;
    unsigned rej;
    const char *node;
    const char *detail;
} cli_fail_f_t;

static void cli_fail_fields(cJSON *root, cli_fail_f_t *f)
{
    double v = 0;
    cJSON *stats = cJSON_GetObjectItem(root, "stats");

    f->stage = cj_num(cJSON_GetObjectItem(root, "stage"), &v) ? (int)v : 0;
    f->rounds = cj_num(cJSON_GetObjectItem(root, "grad_rounds"), &v) ? (unsigned)v : 0;
    f->rej = cj_num(cJSON_GetObjectItem(root, "grad_rejections"), &v) ? (unsigned)v : 0;
    f->err = cj_num(stats ? cJSON_GetObjectItem(stats, "err_code") : NULL, &v)
                 ? (int)v
                 : 0;
    f->node = cj_str(cJSON_GetObjectItem(root, "affected_node"));
    f->detail = cj_str(cJSON_GetObjectItem(root, "err_detail"));
}

/* 把旧式载荷渲染成一行：阶段名 + （轮次/驳回/节点）+ 细节或错误码。 */
static void cli_fail_render_leg(const cli_fail_f_t *f, char *out, size_t cap)
{
    int off;
    int st = f->stage;
    const char *sname = (st > 0 && (size_t)st < sizeof(g_gw_stage_name) / sizeof(g_gw_stage_name[0]))
                            ? g_gw_stage_name[st]
                            : "unknown";

    off = snprintf(out, cap, "失败于 %s", sname);
    if (off > 0 && (size_t)off < cap && (f->rounds || f->rej || f->node[0]))
        off += snprintf(out + off, cap - (size_t)off, "（第 %u 轮，驳回 %u 次%s%s）", f->rounds,
                        f->rej, f->node[0] ? "，节点 " : "", f->node);
    if (off <= 0 || (size_t)off >= cap)
        return;
    if (f->detail[0])
        snprintf(out + off, cap - (size_t)off, "：%s", f->detail);
    else if (f->err)
        snprintf(out + off, cap - (size_t)off, "：err=%d", f->err);
}

int cli_gw_fail_line(const char *data_json, char *out, size_t cap)
{
    if (out && cap)
        out[0] = '\0';
    if (!data_json || !data_json[0] || !out || cap == 0)
        return 0;

    cJSON *root = cJSON_Parse(data_json);
    if (!root)
        return 0;
    /* D-10：结构化失败载荷优先——它比 stage 更贴近调用方需要的决策。 */
    if (cJSON_IsString(cJSON_GetObjectItem(root, AIRY_RS_K_REASON))) {
        int rc = cli_fail_render(root, out, cap);
        cJSON_Delete(root);
        return rc;
    }
    cli_fail_f_t f;
    cli_fail_fields(root, &f);
    if (f.stage <= 0 && !f.detail[0] && f.err == 0) {
        cJSON_Delete(root);
        return 0;
    }
    cli_fail_render_leg(&f, out, cap);
    cJSON_Delete(root);
    return f.err;
}
