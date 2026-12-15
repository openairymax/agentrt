// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_dag_plan.c
 * @brief airy_cli 任务执行域（计划装配面）：airy_task_plan_t → sched_d DAG
 *        线格式装配、提交与 roadmap L2 蓝图回灌。
 *
 * 协议往返与快照解析在 cli_dag.c，节点看板在 cli_dag_board.c；三者以
 * include/cli_dag_int.h 为唯一共享面。空计划以独立错误码上报，不再与
 * 内存不足混同（0.1.21 C-2）。
 */

#include "cli_internal.h"

#include "agent_vocab.h"
#include "cli_dag_int.h"
#include "id_utils.h"

#include "cli_prelude.h"

static const char *cli_handler_role(const char *handler)
{
    if (!handler || handler[0] == '\0')
        return AGENT_VOCAB_FALLBACK;
    if (strncmp(handler, "agent:", 6) == 0)
        return handler + 6;
    return handler;
}

/* 节点 handler 归一（与 DAG 蓝图语义一致）：显式 handler_name 优先，
 * 缺省由 agent_role 派生；无 "agent:" 前缀则补齐。buf 置空串表示无 handler。 */
void cli_node_handler(const airy_task_node_t *nd, char *buf, size_t cap)
{
    if (!nd || !buf || cap == 0)
        return;
    buf[0] = '\0';
    const char *src = nd->task_node_handler_name;
    if ((!src || src[0] == '\0') && nd->task_node_agent_role &&
        nd->task_node_agent_role[0] != '\0')
        src = nd->task_node_agent_role;
    if (!src || src[0] == '\0')
        return;
    if (strncmp(src, "agent:", 6) == 0) {
        AIRY_STRNCPY_TERM(buf, src, cap);
        return;
    }
    snprintf(buf, cap, "agent:%s", src);
}

size_t cli_plan_deps_count(const airy_task_plan_t *plan)
{
    if (!plan)
        return 0;
    size_t total = 0;
    for (size_t i = 0; i < plan->task_plan_node_count; i++) {
        const airy_task_node_t *nd =
            plan->task_plan_nodes ? plan->task_plan_nodes[i] : NULL;
        if (nd && nd->task_node_depends_count > 0 && nd->task_node_depends_on)
            total += nd->task_node_depends_count;
    }
    return total;
}

/* 单个计划节点 → DAG 节点对象（id/goal/role/depends）。goal 仅为计划标签
 * （goal==id）时回退到 task_input，令远端 agent 收到真实任务而非
 * "reactive_1_step1"。节点对象所有权交调用方。 */
static cJSON *dag_node_json(const airy_task_node_t *nd, const char *task_input)
{
    char nid[64];
    char handler[96];

    snprintf(nid, sizeof(nid), "%s", nd->task_node_id ? nd->task_node_id : "node");
    cJSON *nj = cJSON_CreateObject();
    if (!nj)
        return NULL;
    cJSON_AddStringToObject(nj, "id", nid);
    const char *goal = nd->task_node_goal ? nd->task_node_goal : nid;
    if (strcmp(goal, nid) == 0 && task_input && task_input[0])
        goal = task_input;
    cJSON_AddStringToObject(nj, "goal", goal);
    cli_node_handler(nd, handler, sizeof(handler));
    cJSON_AddStringToObject(nj, "role", cli_handler_role(handler));

    cJSON *deps = cJSON_AddArrayToObject(nj, "depends");
    for (size_t e = 0; deps && e < nd->task_node_depends_count; e++) {
        const char *dep = nd->task_node_depends_on ? nd->task_node_depends_on[e] : NULL;
        if (dep && dep[0])
            cJSON_AddItemToArray(deps, cJSON_CreateString(dep));
    }
    return nj;
}

/* 逐节点装配；跳过无法构造的节点。 */
static void dag_nodes_fill(cJSON *nodes, const airy_task_plan_t *plan, const char *task_input)
{
    for (size_t i = 0; i < plan->task_plan_node_count; i++) {
        const airy_task_node_t *nd = plan->task_plan_nodes[i];
        cJSON *nj = nd ? dag_node_json(nd, task_input) : NULL;
        if (nj)
            cJSON_AddItemToArray(nodes, nj);
    }
}

/* 计划 → sched_d DAG 线格式根对象（唯一真相源）。
 *
 * workspace_dir（未设时 NULL）令 sched_d -> agent_d -> runner 执行前 chdir
 * 进任务目录，产物留在调用方工程树而非 daemon 的 cwd。返回 NULL 表示计划
 * 为空或内存不足：两者以 *empty 区分——空计划是输入语义错误，此前被调用方
 * 一律映射为 OUT_OF_MEMORY，用户看到「内存不足」而非「没有可执行的步骤」。 */
static cJSON *dag_plan_json(const airy_task_plan_t *plan, const char *task_input,
                            const char *workspace_dir, int *empty)
{
    char pid[64] = {0};
    char name[80];

    *empty = 0;
    if (!plan || !plan->task_plan_nodes || plan->task_plan_node_count == 0) {
        if (plan)
            *empty = 1;
        return NULL;
    }
    if (plan->task_plan_id && plan->task_plan_id[0])
        AIRY_STRNCPY_TERM(pid, plan->task_plan_id, sizeof(pid));
    else
        airy_generate_plan_id(pid, sizeof(pid));

    cJSON *root = cJSON_CreateObject();
    if (!root)
        return NULL;
    snprintf(name, sizeof(name), "plan_%s", pid);
    cJSON_AddStringToObject(root, "name", name);
    if (task_input && task_input[0])
        cJSON_AddStringToObject(root, "input", task_input);
    if (workspace_dir && workspace_dir[0])
        cJSON_AddStringToObject(root, "workspace_dir", workspace_dir);

    cJSON *nodes = cJSON_AddArrayToObject(root, "nodes");
    if (nodes)
        dag_nodes_fill(nodes, plan, task_input);
    if (!nodes || cJSON_GetArraySize(nodes) == 0) {
        cJSON_Delete(root);
        return NULL;
    }
    return root;
}

/* DR-1 蓝图回灌：把已受理的计划登记进 roadmap L2，使同构任务后续可命中
 * 语义缓存。消费 plan_clone 所有权；注册失败只降低缓存命中率、不阻断执行，
 * 故仅留 trace 不上抛错误。 */
static void dag_absorb_plan(cJSON *plan_clone)
{
    if (!plan_clone)
        return;
    cJSON *params = cJSON_CreateObject();
    if (!params) {
        cJSON_Delete(plan_clone);
        return;
    }
    cJSON_AddItemToObject(params, "plan", plan_clone);

    int err = 0;
    cJSON *root = dag_rpc("sched.absorb", params, 10000, &err);
    if (!root) {
        cli_trace("blueprint", "sched.absorb failed (err=%d): L2 not updated", err);
        return;
    }
    cJSON_Delete(root);
}

airy_err_t cli_dag_submit_remote(const airy_task_plan_t *plan, const char *task_input,
                                 const char *workspace_dir, char **out_dag_id)
{
    if (!plan || !out_dag_id)
        return AIRY_ERR_INVALID_PARAM;
    *out_dag_id = NULL;

    int empty = 0;
    cJSON *dag_obj = dag_plan_json(plan, task_input, workspace_dir, &empty);
    if (!dag_obj)
        return empty ? AIRY_ERR_PLAN_EMPTY : AIRY_ERR_OUT_OF_MEMORY;

    cJSON *params = cJSON_CreateObject();
    if (!params) {
        cJSON_Delete(dag_obj);
        return AIRY_ERR_OUT_OF_MEMORY;
    }
    /* 提交后 dag_obj 归 RPC 消费，回灌需先留副本。 */
    cJSON *absorb_obj = cJSON_Duplicate(dag_obj, 1);
    cJSON_AddItemToObject(params, "dag", dag_obj);

    /* 架构约束（2026-08-25）：统一经 gateway 派发（sched.dag_submit →
     * gateway → SYS_SVC_CALL → sched_d），禁止直连 sched.sock。 */
    int err = 0;
    cJSON *root = dag_rpc("sched.dag_submit", params, 30000, &err);

    if (!root) {
        cJSON_Delete(absorb_obj);
        return (airy_err_t)err;
    }

    cJSON *did = cJSON_GetObjectItem(root, "dag_id");
    if (!cJSON_IsString(did) || !did->valuestring || !did->valuestring[0]) {
        cJSON_Delete(absorb_obj);
        cJSON_Delete(root);
        return AIRY_ERR_STATE_ERROR;
    }
    *out_dag_id = AIRY_STRDUP(did->valuestring);
    if (*out_dag_id)
        dag_absorb_plan(absorb_obj);
    else
        cJSON_Delete(absorb_obj);
    cJSON_Delete(root);
    return *out_dag_id ? AIRY_EOK : AIRY_ERR_OUT_OF_MEMORY;
}
