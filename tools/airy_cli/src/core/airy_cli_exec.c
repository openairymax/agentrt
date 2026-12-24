// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file airy_cli_exec.c
 * @brief Task execution helpers extracted from main.c.
 *
 * Background wait worker (gateway → sched_d, the only execution path), stdin
 * polling during execution, decision-chain submission recording, and task
 * result rendering (JSON success/failure determination).
 */

#include "airy_cli_exec.h"
#include "cli_internal.h"
#include "cli_render.h"

/* 0.1.16 B2：corekern 总伞头已摘除，错误码契约由 airy_types.h 提供
 * （经 airy_cli_exec.h/cli_internal.h 传入）。 */
#include "logger.h"
#include "airy_memory.h"
#include "string_compat.h"

#ifdef AIRY_HAS_CJSON
#include <cjson/cJSON.h>
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void *cli_task_wait_worker(void *arg)
{
    cli_task_wait_ctx_t *c = (cli_task_wait_ctx_t *)arg;
    if (!c)
        return NULL;
    c->err = cli_dag_wait_remote(c->exec_id, &c->result);
    c->done = 1;
    return NULL;
}

#ifdef AIRY_HAS_CJSON
/* 结果体自述的成败：status 优先，缺失时看 success / error。 */
static int body_ok(const cJSON *obj)
{
    const cJSON *st = cJSON_GetObjectItem(obj, "status");
    const cJSON *ok = cJSON_GetObjectItem(obj, "success");
    const cJSON *errj = cJSON_GetObjectItem(obj, "error");

    if (cJSON_IsString(st) && st->valuestring)
        return strcmp(st->valuestring, "completed") == 0;
    if (cJSON_IsBool(ok))
        return cJSON_IsTrue(ok);
    if (cJSON_IsString(ok) && ok->valuestring)
        return strcmp(ok->valuestring, "true") == 0;
    if (cJSON_IsString(errj) && errj->valuestring[0])
        return 0;
    return 0;
}
#endif

/* 结果体自述的成败：只有显式 completed/成功才判成功，解析失败或未声明
 * 终态一律失败关闭，避免上游异常被静默当成任务完成。 */
static int task_ok_probe(const char *result)
{
#ifdef AIRY_HAS_CJSON
    cJSON *rstat = cJSON_Parse(result);
    int ok;

    if (!rstat)
        return 0;
    ok = body_ok(rstat);
    cJSON_Delete(rstat);
    return ok;
#else
    if (strstr(result, "\"status\":\"completed\"") ||
        strstr(result, "\"success\":true"))
        return 1;
    return 0;
#endif
}

/* 单次 JSON 信封：成功携带 result，失败携带错误码。 */
static void json_emit(const char *exec_id, int ok, const char *result, airy_err_t err)
{
    const char *dag_id = exec_id ? exec_id : "";

#ifdef AIRY_HAS_CJSON
    cJSON *jroot = cJSON_CreateObject();
    char *js;

    if (!jroot)
        return;
    cJSON_AddStringToObject(jroot, "role", "super_agent");
    cJSON_AddStringToObject(jroot, "type", "task");
    cJSON_AddBoolToObject(jroot, "success", ok);
    cJSON_AddStringToObject(jroot, "dag_id", dag_id);
    if (ok)
        cJSON_AddStringToObject(jroot, "result", result ? result : "");
    else
        cJSON_AddNumberToObject(jroot, "code", (double)(int)err);
    js = cJSON_PrintUnformatted(jroot);
    if (js) {
        cli_outf("%s\n", js);
        cJSON_free(js);
    }
    cJSON_Delete(jroot);
#else
    if (ok)
        cli_outf("{\"role\":\"super_agent\",\"type\":\"task\",\"success\":true,"
                 "\"dag_id\":\"%s\",\"result\":\"%s\"}\n",
                 dag_id, result ? result : "");
    else
        cli_outf("{\"role\":\"super_agent\",\"type\":\"task\",\"success\":false,"
                 "\"dag_id\":\"%s\",\"code\":%d}\n",
                 dag_id, (int)err);
#endif
}

int cli_task_result_render(const char *result, airy_err_t err, const char *exec_id, int canceled)
{
    int ok = (err == AIRY_EOK && result) ? task_ok_probe(result) : 0;

    if (canceled) {
        cli_print_line("Sub cancel Agent", "Task aborted (stopped after the current node).");
        cli_trace("result", "%s canceled", CLI_ICON_CROSS);
        return ok;
    }
    if (err == AIRY_EOK && result) {
        cli_print_status("phase", "结果汇总");
        if (g_cli_json_mode)
            json_emit(exec_id, ok, result, err);
        else
            cli_print_result(result);
        cli_trace("result", "%s success=%d", ok ? CLI_ICON_CHECK : CLI_ICON_CROSS, ok ? 1 : 0);
    } else if (g_cli_json_mode) {
        json_emit(exec_id, 0, NULL, err);
    } else {
        char line[128];

        snprintf(line, sizeof(line), "任务执行无结果：%s", cli_err_desc((int)err));
        cli_print_line("Super Agent:执行结果", line);
    }
    return ok;
}
