// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_dag.c
 * @brief airy_cli 任务执行域（协议面）：sched_d DAG 的 gateway 往返、
 *        快照解析、终态聚合与等待/取消/枚举。
 *
 * 计划 → 线格式装配在 cli_dag_plan.c，节点进度看板在 cli_dag_board.c，
 * 三者以 include/cli_dag_int.h 为唯一共享面。快照每轮只发一次
 * sched.dag_status，状态面与节点面共用同一份解析结果（0.1.17 R4-①）。
 * 等待轮询按无进展退避 200ms → 1.6s，保留约 2h 预算。
 */

#include "cli_internal.h"

#include "cli_dag_int.h"
#include "cli_gw_json.h" /* 架构约束 2026-08-25：统一经 gateway 派发 */
#include "cli_prelude.h"

/* ==================== sched_d blueprint DAG over gateway ====================
 */

/*
 * Protocol alignment (gateway 转发 sched_d 的 JSON-RPC 2.0 线格式):
 *   - sched.dag_submit: params {"dag":{name,input,workspace_dir,
 *     nodes:[{id,goal,role,depends}]}}; returns {"dag_id","status"}
 *   - sched.dag_status: params {"dag_id"}, returns a board snapshot
 *     (status/progress/node_count/nodes[])
 *   - sched.dag_cancel: params {"dag_id"}
 */

/* 单字段 params 对象 {"key": value}（所有权交 dag_rpc/cli_gw_json 消费）。 */
cJSON *dag_p1(const char *key, const char *val)
{
    cJSON *obj = cJSON_CreateObject();

    if (!obj)
        return NULL;
    cJSON_AddStringToObject(obj, key, val ? val : "");
    return obj;
}

/* 经 gateway 调一处 DAG 方法并解析回包根；失败返回 NULL 且写 *err。 */
cJSON *dag_rpc(const char *method, cJSON *params, int timeout_ms, int *err)
{
    cJSON *root = NULL;

    if (!params) {
        *err = AIRY_ERR_OUT_OF_MEMORY;
        return NULL;
    }
    *err = cli_gw_json(method, params, timeout_ms, &root);
    return root;
}

/* ==================== dag_status 快照（单次拉取 SSoT） ====================
 * 板卡轮询每轮只发一次 sched.dag_status，状态面与节点面共用同一份解析结果。
 * 此前两条消费路径各自发起一次 RPC，每轮 2 次重复请求把 sched_d 打成
 * 200ms 周期的短连接洪泛（0.1.17 R4-① 根因）。 */

cli_dag_snapshot_t *cli_dag_snapshot_fetch(const char *dag_id)
{
    if (!dag_id || !dag_id[0])
        return NULL;

    cJSON *params = dag_p1("dag_id", dag_id);
    if (!params)
        return NULL;

    /* 架构约束（2026-08-25）：统一经 gateway 派发（sched.dag_status） */
    int err = 0;
    cJSON *root = dag_rpc("sched.dag_status", params, 10000, &err);

    if (!root)
        return NULL;

    cli_dag_snapshot_t *snap = (cli_dag_snapshot_t *)AIRY_CALLOC(1, sizeof(cli_dag_snapshot_t));
    if (!snap) {
        cJSON_Delete(root);
        return NULL;
    }
    snap->root = root;
    AIRY_STRNCPY_TERM(snap->dag_id, dag_id, sizeof(snap->dag_id));
    return snap;
}

void cli_dag_snapshot_free(cli_dag_snapshot_t *snap)
{
    if (!snap)
        return;
    if (snap->root)
        cJSON_Delete(snap->root);
    AIRY_FREE(snap);
}
/* cJSON 字符串取值：非字符串、空指针一律回落 dflt（空串表示字段缺失）。 */
const char *json_str(const cJSON *obj, const char *key, const char *dflt)
{
    const cJSON *v = cJSON_GetObjectItem(obj, key);

    return (cJSON_IsString(v) && v->valuestring) ? v->valuestring : dflt;
}

const char *cli_dag_snapshot_state(const cli_dag_snapshot_t *snap)
{
    if (!snap || !snap->root)
        return "unknown";
    return json_str(snap->root, "status", "unknown");
}

/* 节点自述文本：output 优先，其次 error；均为空则返回 NULL。
 * out_id 可缺省，非空时写回节点编号（缺失记 "?"）。 */
static const char *node_text(const cJSON *nj, const char **out_id)
{
    const char *out = json_str(nj, "output", "");
    const char *err = json_str(nj, "error", "");

    if (out_id)
        *out_id = json_str(nj, "id", "?");
    if (out[0])
        return out;
    return err[0] ? err : NULL;
}

/* 汇总缓冲预算：基座 + 每段编号/分隔/正文余量。 */
static size_t agg_cap(const cJSON *nodes, int nsz)
{
    size_t cap = 4096;

    for (int i = 0; i < nsz; i++) {
        const cJSON *nj = cJSON_GetArrayItem(nodes, i);
        const char *txt = nj ? node_text(nj, NULL) : NULL;

        if (txt)
            cap += strlen(txt) + 128;
    }
    return cap;
}

/* 追加 "[id] text"，段间双换行；越界即置 off=cap 令调用方停写。 */
static void agg_append(char *buf, size_t cap, size_t *off, const char *id, const char *txt)
{
    int w;

    if (*off > 0 && *off < cap - 1) {
        snprintf(buf + *off, cap - *off, "\n\n");
        *off += 2;
    }
    w = snprintf(buf + *off, cap - *off, "[%s] %s", id, txt);
    if (w < 0 || (size_t)w >= cap - *off)
        *off = cap;
    else
        *off += (size_t)w;
}

/* 终态汇总信封：dag_id/status 恒定，output 为逐节点文本拼接。 */
static char *dag_aggregate(const cli_dag_snapshot_t *snap, const char *status)
{
    cJSON *agg = cJSON_CreateObject();
    cJSON *nodes;
    int nsz;
    size_t cap;
    char *buf;
    char *out;

    if (!agg)
        return NULL;
    cJSON_AddStringToObject(agg, "dag_id", snap->dag_id);
    cJSON_AddStringToObject(agg, "status", status);
    nodes = cJSON_GetObjectItem(snap->root, "nodes");
    nsz = (nodes && cJSON_IsArray(nodes)) ? cJSON_GetArraySize(nodes) : 0;
    cap = agg_cap(nodes, nsz);
    buf = (char *)AIRY_MALLOC(cap);
    if (buf) {
        size_t off = 0;

        buf[0] = '\0';
        for (int i = 0; i < nsz && off < cap; i++) {
            const cJSON *nj = cJSON_GetArrayItem(nodes, i);
            const char *id = "?";
            const char *txt = nj ? node_text(nj, &id) : NULL;

            if (txt)
                agg_append(buf, cap, &off, id, txt);
        }
        cJSON_AddStringToObject(agg, "output", buf);
        AIRY_FREE(buf);
    }
    out = cJSON_PrintUnformatted(agg);
    cJSON_Delete(agg);
    return out;
}

/* Consume one fetched snapshot: progress = done nodes / node_count. At the
 * final state, aggregate node outputs/errors into a root-level output. */
cli_dag_poll_rc_t cli_dag_snapshot_poll(const cli_dag_snapshot_t *snap, double *out_progress,
                                        char *out_state, size_t state_cap, char **out_result)
{
    const char *status;
    cJSON *nc;
    cJSON *pg;
    double node_n;
    double done_n;
    int terminal;

    if (out_result)
        *out_result = NULL;
    if (!snap || !snap->root || !out_progress || !out_state || state_cap == 0)
        return CLI_DAG_POLL_ERROR;

    status = cli_dag_snapshot_state(snap);
    snprintf(out_state, state_cap, "%s", status);
    nc = cJSON_GetObjectItem(snap->root, "node_count");
    pg = cJSON_GetObjectItem(snap->root, "progress");
    node_n = cJSON_IsNumber(nc) ? nc->valuedouble : 0.0;
    done_n = cJSON_IsNumber(pg) ? pg->valuedouble : 0.0;
    *out_progress = node_n > 0.0 ? done_n / node_n : 0.0;

    terminal = cli_state_terminal(status);
    if (terminal && out_result)
        *out_result = dag_aggregate(snap, status);
    return terminal ? CLI_DAG_POLL_DONE : CLI_DAG_POLL_ACTIVE;
}
/* Enumerate remote DAGs over the gateway (sched.dag_list). 0.1.9 M1-1c:
 * CLI /status 与 TUI board 查询面迁到 sched_d 权威 DAG 表（本地 work_hall
 * 实例表已无写入方，展示迁远程后本地 hall 仅剩生命周期，C2d 退役）。
 * items 由调用方提供容量 cap，实际条数写回 *out_count（超出截断）。 */
airy_err_t cli_dag_list_remote(cli_dag_item_t *items, size_t cap, size_t *out_count)
{
    if (!items || cap == 0 || !out_count)
        return AIRY_ERR_INVALID_PARAM;
    *out_count = 0;

    int err = 0;
    cJSON *root = dag_rpc("sched.dag_list", cJSON_CreateObject(), 10000, &err);

    if (!root)
        return (airy_err_t)err;

    cJSON *dags = cJSON_GetObjectItem(root, "dags");
    int n = (dags && cJSON_IsArray(dags)) ? cJSON_GetArraySize(dags) : 0;
    if (n > (int)cap)
        n = (int)cap;
    for (int i = 0; i < n; i++) {
        cJSON *dj = cJSON_GetArrayItem(dags, i);
        if (!dj)
            continue;
        cli_dag_item_t *it = &items[*out_count];
        AIRY_STRNCPY_TERM(it->dag_id, json_str(dj, "dag_id", ""), sizeof(it->dag_id));
        AIRY_STRNCPY_TERM(it->name, json_str(dj, "name", ""), sizeof(it->name));
        AIRY_STRNCPY_TERM(it->status, json_str(dj, "status", ""), sizeof(it->status));
        cJSON *nc = cJSON_GetObjectItem(dj, "node_count");
        cJSON *pg = cJSON_GetObjectItem(dj, "progress");
        it->node_count = (cJSON_IsNumber(nc) && nc->valuedouble > 0)
                             ? (size_t)nc->valuedouble
                             : 0;
        it->done = (cJSON_IsNumber(pg) && pg->valuedouble > 0) ? (size_t)pg->valuedouble : 0;
        (*out_count)++;
    }

    cJSON_Delete(root);
    return AIRY_EOK;
}

/* Cancel a remote DAG over the gateway (shared by Ctrl+C wait abort and the
 * TUI task-board cancel action). 架构约束（2026-08-25）：统一经 gateway 派发
 * （sched.dag_cancel → gateway → SYS_SVC_CALL → sched_d），禁止直连。 */
airy_err_t cli_dag_cancel_remote(const char *dag_id)
{
    if (!dag_id || !dag_id[0])
        return AIRY_ERR_INVALID_PARAM;

    cJSON *params = dag_p1("dag_id", dag_id);
    if (!params)
        return AIRY_ERR_OUT_OF_MEMORY;

    cJSON *root = NULL;
    int rc = cli_gw_json("sched.dag_cancel", params, 5000, &root);
    cJSON_Delete(root);
    return rc == AIRY_SUCCESS ? AIRY_EOK : (airy_err_t)rc;
}

/* Wait dag_status until the final state. Ctrl+C propagates: really calls
 * sched.dag_cancel to abort the remote DAG. Poll interval backs off
 * 200ms → 1.6s while the DAG makes no progress (reset on any change), so a
 * long-running task no longer floods the daemon with short-lived
 * connections at ~5Hz; the ~2h budget is preserved (4500 polls ≈ 2h at
 * the capped interval). */
#define CLI_DAG_WAIT_MAX_POLLS 4500
#define CLI_DAG_WAIT_BASE_MS 200
#define CLI_DAG_WAIT_MAX_MS 1600
#define CLI_DAG_WAIT_SLICE_MS 100

airy_err_t cli_dag_wait_remote(const char *dag_id, char **out_result)
{
    if (!dag_id || !out_result)
        return AIRY_ERR_INVALID_PARAM;
    *out_result = NULL;

    int interval_ms = CLI_DAG_WAIT_BASE_MS;
    char last_state[16] = "";
    double last_prog = -1.0;

    for (int poll = 0; poll < CLI_DAG_WAIT_MAX_POLLS; poll++) {
        if (g_cli_cancel) {
            (void)cli_dag_cancel_remote(dag_id);
            return AIRY_ERR_CANCELED;
        }

        double prog = 0.0;
        char st[16];
        char *final_result = NULL;
        cli_dag_snapshot_t *snap = cli_dag_snapshot_fetch(dag_id);
        if (!snap)
            return AIRY_ERR_GENERIC_FAIL;
        cli_dag_poll_rc_t prc =
            cli_dag_snapshot_poll(snap, &prog, st, sizeof(st), &final_result);
        cli_dag_snapshot_free(snap);
        if (prc == CLI_DAG_POLL_DONE) {
            if (final_result) {
                *out_result = final_result;
                return AIRY_EOK;
            }
            return AIRY_ERR_STATE_ERROR;
        }

        if (strcmp(st, last_state) != 0 || (prog - last_prog) >= 0.01) {
            interval_ms = CLI_DAG_WAIT_BASE_MS;
            snprintf(last_state, sizeof(last_state), "%s", st);
            last_prog = prog;
        } else if (interval_ms < CLI_DAG_WAIT_MAX_MS) {
            interval_ms *= 2;
        }

        int remain = interval_ms;
        while (remain > 0 && !g_cli_cancel) {
            int slice =
                (remain > CLI_DAG_WAIT_SLICE_MS) ? CLI_DAG_WAIT_SLICE_MS : remain;
            airy_sleep_ms((unsigned)slice);
            remain -= slice;
        }
    }
    return AIRY_ERR_TIMEOUT;
}
