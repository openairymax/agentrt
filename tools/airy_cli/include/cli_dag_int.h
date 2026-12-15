// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_dag_int.h
 * @brief DAG 执行域模块内契约：协议面（cli_dag.c）、计划装配面
 *        （cli_dag_plan.c）与节点看板（cli_dag_board.c）之间唯一共享面。
 *
 * 分层边界：协议面持有 gateway 往返与快照解析，计划装配面只做线格式
 * 装配与提交，看板面只消费已取回的快照做 diff 展示；三者共用快照结构与
 * JSON 取值助手，避免重复实现协议细节。
 */

#ifndef AIRY_RT_CLI_DAG_INT_H
#define AIRY_RT_CLI_DAG_INT_H

#include "cli_internal.h"

#include <cjson/cJSON.h>

#ifdef __cplusplus
extern "C" {
#endif

/* sched.dag_status 快照（root 所有权归 cli_dag.c，free 时释放）。 */
struct cli_dag_snapshot {
    cJSON *root;
    char dag_id[64];
};

cJSON *dag_p1(const char *key, const char *val);
cJSON *dag_rpc(const char *method, cJSON *params, int timeout_ms, int *err);
const char *json_str(const cJSON *obj, const char *key, const char *dflt);
const char *cli_dag_snapshot_state(const cli_dag_snapshot_t *snap);

#ifdef __cplusplus
}
#endif

#endif /* AIRY_RT_CLI_DAG_INT_H */
