// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_models.c
 * @brief 模型连接表自检视图（0.1.21 A-7）：供 airymaxrt doctor 区分
 *        「本地模型 / 缺 key / 已配 key」，不做联网探测。
 *
 * 解析仍走 commons yaml_minimal（与 llm_d 同一解析件），输出 NDJSON：
 * 一行一个连接，只报告 env 名与是否存在，绝不输出密钥值。密钥存在性
 * 与运行期一致——先看进程环境，再看 secrets.env 的非空值。
 */

#include "airy_cli_cmd_internal.h"
#include "cli_gw.h"
#include "cli_internal.h"
#include "platform_paths.h"
#include "yaml_minimal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CLI_MODEL_ENV_MAX 64

static int env_present(const char *name)
{
    const char *v = getenv(name);

    return v != NULL && v[0] != '\0';
}

/* 值语义：去首引号后非空且非引号/换行即视为已配置。 */
static int env_value_set(const char *q)
{
    if (*q == '"')
        q++;
    return *q != '\0' && *q != '"' && *q != '\n' && *q != '\r';
}

/* 判断单行是否为 name= 且值非空。 */
static int line_has_key(const char *line, const char *name)
{
    size_t nlen = strlen(name);
    const char *p = line;
    const char *q;

    while (*p == ' ' || *p == '\t')
        p++;
    if (*p == '\0' || *p == '\n' || *p == '\r' || *p == '#')
        return 0;
    if (strncmp(p, name, nlen) != 0)
        return 0;
    q = p + nlen;
    while (*q == ' ' || *q == '\t')
        q++;
    if (*q != '=')
        return 0;
    q++;
    while (*q == ' ' || *q == '\t')
        q++;
    return env_value_set(q);
}

/* secrets.env 的值语义与运行期 sec_resolve_key 一致：允许两侧空白，
 * 双引号包裹视为字面值，引号内为空即视为未配置。 */
static int file_has_key(const char *path, const char *name)
{
    FILE *f;
    char line[512];
    int found = 0;

    f = fopen(path, "r");
    if (!f)
        return 0;
    while (!found && fgets(line, sizeof(line), f))
        found = line_has_key(line, name);
    fclose(f);
    return found;
}

static const char *node_str(const struct yaml_node *n, const char *key)
{
    return yaml_as_string(yaml_get(n, key), "");
}

/* 行号映射与 /apikey set 同规则：未声明 api_key_env 时取 MODEL_<行号>_API_KEY。 */
static void key_env_of(const struct yaml_node *row, size_t idx, const char *mode,
                       char *out, size_t cap)
{
    const char *decl = node_str(row, "api_key_env");

    out[0] = '\0';
    if (decl[0] != '\0') {
        snprintf(out, cap, "%s", decl);
    } else if (strcmp(mode, "api") == 0) {
        snprintf(out, cap, "MODEL_%zu_API_KEY", idx + 1);
    }
}

static void emit_row(const struct yaml_node *row, size_t idx, const char *secrets,
                     int json)
{
    const char *mode = node_str(row, "mode");
    /* api_format 决定鉴权与探测方式（messages 用 x-api-key 且需版本头），
     * 缺失或未知按运行期同规则回落 chat。 */
    const char *api_format = node_str(row, "api_format");
    char env[CLI_MODEL_ENV_MAX];
    char esc[5][CLI_MODEL_ENV_MAX * 2];
    int has_key;

    if (strcmp(api_format, "chat") != 0 && strcmp(api_format, "messages") != 0 &&
        strcmp(api_format, "local") != 0)
        api_format = "chat";
    key_env_of(row, idx, mode, env, sizeof(env));
    has_key = env[0] != '\0' &&
              (env_present(env) || file_has_key(secrets, env));
    if (!json) {
        cli_outf("name=%s mode=%s api_format=%s base_url=%s key_env=%s has_key=%d\n",
                 node_str(row, "name"), mode, api_format,
                 node_str(row, "base_url"), env, has_key);
        return;
    }
    cli_json_esc(esc[0], sizeof(esc[0]), node_str(row, "name"));
    cli_json_esc(esc[1], sizeof(esc[1]), mode);
    cli_json_esc(esc[2], sizeof(esc[2]), node_str(row, "base_url"));
    cli_json_esc(esc[3], sizeof(esc[3]), env);
    cli_json_esc(esc[4], sizeof(esc[4]), api_format);
    cli_outf("{\"schema\":1,\"name\":\"%s\",\"mode\":\"%s\",\"api_format\":\"%s\","
             "\"base_url\":\"%s\",\"key_env\":\"%s\",\"has_key\":%d}\n",
             esc[0], esc[1], esc[4], esc[2], esc[3], has_key);
}

/* C-19：模型槽位（t2/t1f/t1p）只读视图与热切换。读写都经 gateway 转发
 * llm.slots_get / llm.slots_set，CLI 不直接改文件——配置面与运行期必须
 * 同源，避免两处说法不一致。
 * D-6：list/use/remove 走本地模型注册表（cli_model_reg.c）；slot 前缀与
 * get/无参仍为槽位视图，保持既有脚本兼容。 */
int cli_cmd_model(int argc, char *argv[])
{
    char params[640];
    char esc_role[128];
    char esc_model[512];
    char *res = NULL;
    int is_slot = 0;
    int rc;

    while (argc > 0 && strcmp(argv[0], "slot") == 0) {
        is_slot = 1;
        argc--;
        argv++;
    }
    if (!is_slot && argc > 0 &&
        (strcmp(argv[0], "list") == 0 || strcmp(argv[0], "use") == 0 ||
         strcmp(argv[0], "remove") == 0))
        return cli_model_reg(argc, argv);
    if (argc == 0 || strcmp(argv[0], "get") == 0 || strcmp(argv[0], "list") == 0) {
        rc = cli_gw_call("llm.slots_get", NULL, CLI_RPC_TIMEOUT_MS, &res);
    } else if (strcmp(argv[0], "set") == 0 && argc >= 3) {
        cli_json_esc(esc_role, sizeof(esc_role), argv[1]);
        cli_json_esc(esc_model, sizeof(esc_model), argv[2]);
        snprintf(params, sizeof(params), "{\"role\":\"%s\",\"model\":\"%s\"}", esc_role,
                 esc_model);
        rc = cli_gw_call("llm.slots_set", params, CLI_RPC_TIMEOUT_MS, &res);
    } else {
        cli_outf("用法: airy_cli model list | use <model> | "
                 "remove <model> [--yes] [--force]\n"
                 "      airy_cli model slot [get|list] | "
                 "model slot set <t2|t1f|t1p> <model_id>\n");
        return 2;
    }
    if (rc != 0) {
        cli_outf("airy_cli: model slot 失败（%d）：%s\n", rc, cli_gw_last_err());
        AIRY_FREE(res);
        return 2;
    }
    cli_outf("%s\n", res ? res : "{}");
    AIRY_FREE(res);
    return 0;
}

int cli_cmd_models(int argc, char *argv[])
{
    char path[AIRY_PATH_MAX];
    char secrets[AIRY_PATH_MAX];
    const char *file = NULL;
    yaml_document_t *doc;
    struct yaml_node *rows;
    size_t n;
    int json = g_cli_json_mode;

    for (int i = 0; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            json = 1;
        } else if (strcmp(argv[i], "--file") == 0 && i + 1 < argc) {
            file = argv[++i];
        } else {
            cli_outf("airy_cli: models 不认识参数 %s\n", argv[i]);
            return 2;
        }
    }
    if (file)
        snprintf(path, sizeof(path), "%s", file);
    else
        snprintf(path, sizeof(path), "%s/model.yaml", airy_config_dir());
    snprintf(secrets, sizeof(secrets), "%s/secrets.env", airy_config_dir());

    doc = yaml_create();
    if (!doc || yaml_parse_file(doc, path) != AIRY_SUCCESS) {
        cli_outf("airy_cli: 无法解析 %s（%s）\n", path,
                 doc ? yaml_get_error(doc) : "内存不足");
        yaml_destroy(doc);
        return 2;
    }
    rows = yaml_get(yaml_root(doc), "models");
    n = yaml_size(rows);
    if (n == 0) {
        cli_outf("airy_cli: %s 无 models 表（需 model.yaml v3 的 models: 列表）\n",
                 path);
        yaml_destroy(doc);
        return 2;
    }
    for (size_t i = 0; i < n; i++)
        emit_row(yaml_get_index(rows, i), i, secrets, json);
    yaml_destroy(doc);
    return 0;
}
