// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file cli_internal.h
 * @brief Internal shared header for airy_cli: macros, types, globals and prototypes.
 *
 * Shared compile-time constants (terminal colors, CLI_SEP, AIRY_CLI_VERSION,
 * CLI_HISTORY_MAX_MSGS), shared structs (cli_command_t / cli_cmd_ctx_t /
 * cli_dag_poll_rc_t), extern globals (g_cli_cancel /
 * g_history_roles / g_history_contents / g_history_count / CLI_COMMANDS)
 * and cross-file function prototypes.
 */

#ifndef AIRY_CLI_INTERNAL_H
#define AIRY_CLI_INTERNAL_H

/* 0.1.16 B2：CLI 为 gateway 纯客户端，仅依赖 commons 用户态错误码契约，
 * 不再引用 corekern 总伞头 airy_rt.h（进程内微内核已收回）。 */
#include "airy_types.h"
#include "loop.h"
#include "platform.h"
#include "cognition.h"
#include "gccp.h"
#include "logger.h"
#include "logging.h"
#include "airy_memory.h"
#include "string_compat.h"
#include "daemon_rpc_client.h"
#include "daemon_cmds.h"
#include "cli_render.h"
/* P1-6 / IS-14（0.1.21）：C 侧行式 TUI 套件已退役，公共头不再暴露
 * cli_tui.h；交互宿主统一为 Rust TUI（cli_run_tui_frontend）。 */

#include <signal.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CLI_SEP "  ──────────────────────────────────────────────"

/* 版本号 SSoT（2.6.2 Unify Design）：唯一来源为 agent-workload/VERSION，
 * 由 airy_cli/CMakeLists.txt 构建期解析并通过 target_compile_definitions
 * 注入 AIRY_CLI_VERSION；此处仅作漂移免疫回退，防止未走 CMake 注入的
 * 独立编译（如 IDE 单文件编译）出现未定义宏。回退值 "0.0.0-dev" 不含
 * 任何真实发布号，故源码内不存在需人肉同步的版本副本；版本更新只改
 * VERSION 文件一处，CLI 与 TUI 自动同步。 */
#ifndef AIRY_CLI_VERSION
#define AIRY_CLI_VERSION "0.0.0-dev"
#endif

/* Startup header height (compact: brand + model slots + blank line).
 * 0.1.7 改版：弃用固定滚动区三区布局，头部打印一次随内容滚动；
 * 仅全屏 TUI 模式退出重建三区时仍以该行数 pin。 */
#define CLI_HDR_LINES 3

/* Max chat history messages: 30 by default (~15 rounds); AIRY_CHAT_HISTORY_ROUNDS
  * overrides it in rounds (messages = rounds*2). Capped at 60, aligned with
  * the 64-message cap in build_llm_request_json. When full, the oldest round
  * (user+assistant) is dropped, keeping FIFO. */
#define CLI_HISTORY_MAX_MSGS 60

/* CLI 整轮记忆记录的线格式 SSoT：cli_chat_memory.c 写入、cli_chat_session.c
 * 还原、airy_cli_cmd_cognition.c 展示剥离共用同一组字面量。
 * CLI_TURN_REASON_SEP 自 0.1.18 B4 起只读不写：写侧不再产生该段（思考链
 * 不入长期记忆），保留定义供还原侧从历史记录正文中剥离旧数据。
 * 前缀字节数一律用 (sizeof(X) - 1) 求取，禁止硬编码——"用户: " 在 UTF-8 下
 * 为 8 字节（"用户" 6 + ": " 2），历史上误记为 9，使 "用户: " 前缀过滤分支
 * 永不命中（把字面量 NUL 也纳入比较），自我回灌与面板前缀剥离同时失效。 */
#define CLI_TURN_USER_PREFIX "用户: "
#define CLI_TURN_USER_PREFIX_LEN (sizeof(CLI_TURN_USER_PREFIX) - 1)
#define CLI_TURN_AGENT_SEP "\nAgentRT: "
#define CLI_TURN_AGENT_SEP_LEN (sizeof(CLI_TURN_AGENT_SEP) - 1)
#define CLI_TURN_REASON_SEP "\n[reasoning] "
#define CLI_TURN_REASON_SEP_LEN (sizeof(CLI_TURN_REASON_SEP) - 1)

/* 命令类别：/help 按组展示，避免 26 个命令平铺淹没关键入口。 */
typedef enum {
    CLI_CAT_SESSION = 0, /* 会话控制：/help /clear /quit /tui /sanitize */
    CLI_CAT_SYSTEM,      /* 系统状态：status/chain/daemon/rpc/stats 等 */
    CLI_CAT_RESOURCE,    /* 资源查询：agents/tools/hooks/models/mem 等 */
    CLI_CAT_SECURITY,    /* 安全与权限：vault/perm/security/notify */
} cli_cmd_category_t;

typedef struct {
    const char *name;
    const char *desc;
    /* 一行用法（形如 "/rpc <ns>.<method> [json]"，社区反馈②）：
     * needs_args 缺参提示与 /help <cmd> 单命令查询的权威参数形态。 */
    const char *usage;
    cli_cmd_category_t category;
    int needs_args;
    int (*fn)(const char *arg, void *ctx);
} cli_command_t;

typedef struct {
    int *quit;
    /* 0.1.17 R5-G6：/tui 切换请求——主循环内 fork agentrt-tui 子进程
     * （唯一实现 cli_run_tui_frontend），TUI 退出后回到行式对话。 */
    int *switch_tui;
} cli_cmd_ctx_t;

typedef enum { CLI_DAG_POLL_ACTIVE = 0, CLI_DAG_POLL_DONE, CLI_DAG_POLL_ERROR } cli_dag_poll_rc_t;

/* Global runtime state (defined in main.c) */
extern volatile sig_atomic_t g_cli_cancel;

/* 1.3 推理语言策略服务面化（M1-1c）：CLI 不再持有 language-policy 句柄，
 * 输入标准化/输出后处理经 gateway → think.lang_*（think_d 承载）；
 * g_cli_lang_sys_prompt 为 OWNER，每轮输入覆盖前释放；g_cli_lang_output
 * 为 wire 语言值（0=未知/1=中文/2=英文）。 */
extern char *g_cli_lang_sys_prompt;
extern int g_cli_lang_output;

/* Server one-shot mode (-p/--print): no banner/prompt/TUI, single-turn
 * execution then exit. --json switches the final result to JSON. Defined
 * in main.c; read by the render layer to keep output clean. */
extern int g_cli_print_mode;
extern int g_cli_json_mode;
/* 0.1.21 D-15：事件流出口（--events ndjson）与静音开关（--quiet）。
 * 事件模式下 stdout 只承载 NDJSON 帧，人类可读输出改道 stderr。 */
extern int g_cli_events_mode;
extern int g_cli_quiet;
/* 非交互任务模式一次性 GCCP 答案 JSON（--gccp-answers，-p 任务模式用）。 */
extern const char *g_cli_gccp_answers;
/* 非交互任务模式成功判据 JSON（--success-criteria，-p 任务模式用）。 */
extern const char *g_cli_success_criteria;
/* /task <目标> 显式任务模式：本轮以 mode=task 提交，不交由规则降级 chat。 */
extern int g_cli_task_mode;
/* --allow-dangerous：调用方显式接受高危工具风险（透传 task.submit）。 */
extern int g_cli_allow_dangerous;
/* C-10（0.1.21）：--verbose 打开失败归因的原始错误 data 输出；默认仅
 * 一行「失败在哪一环」。定义在 main.c，网关错误层只读。 */
extern int g_cli_verbose;

/* 全屏 TUI 渲染层模式（--tui）：airy_cli 调起 agentrt-tui 子进程并回传
 * 退出码，CLI 自身不初始化终端。与 -p 互斥。 */
extern int g_cli_tui_mode;

/* 行式前端模式（--legacy-tui，S30-P0-2）：默认交互宿主已切 Rust TUI，
 * 本开关用于无 TUI 产物的环境与排障对照。 */
extern int g_cli_legacy_tui;

/* 会话恢复视图模式（--continue / --resume，0.1.17 R5-G5）：启动时读一次
 * mem.recent 装配 g_history_*，前端不落任何本地会话状态。 */
extern int g_cli_resume_mode;

/* TUI 前端子进程唯一入口（airy_cli_frontend.c）：--tui 模式与 /tui 切换
 * 共用；返回 TUI 退出码（126=调起失败，128+N=信号终止）。异常退出仅渲染
 * 可判读错误，不做接力降级（R5-G6 判据④）。 */
int cli_run_tui_frontend(int resume);

/* 0.1.21 A-6：JSON 字符串转义（Windows 路径含反斜杠，双引号亦须转义）。
 * paths 与 models 两个自证子命令共用，禁止各写一份转义。 */
void cli_json_esc(char *dst, size_t cap, const char *src);

/* 0.1.21 A-7：模型连接表快照（NDJSON 一行一连接）。doctor 据此区分
 * 本地模型 / 缺 key / 已配 key；不联网、不输出密钥值。 */
int cli_cmd_models(int argc, char *argv[]);

/**
 * @brief 模型槽位视图/热切换（C-19）：`model slot [get|set <role> <model>]`。
 *
 * 经 gateway 调 llm.slots_get / llm.slots_set；set 由 llm_d 校验注册表、
 * 持久化 model.yaml 并热重载，CLI 不直接改文件。
 *
 * @return 0 成功；2 用法错误或 RPC 失败
 */
int cli_cmd_model(int argc, char *argv[]);

/* 0.1.21 S-P0-04：model.yaml 的 tool_rounds 消费面。返回该模型的工具
 * 回路轮上限；模型未登记或条目未声明时返回 0，调用方沿用 CLI 缺省
 * （CLI_CHAT_TOOL_MAX_ROUNDS）。 */
int cli_mdl_rounds(const char *model);

/* 0.1.21 P0-4：安装完整性自证（`status [--json]`）。bin 目录逐文件实测
 * sha256，输出绝对路径/版本/sha256；六个核心件任一缺失 → 退出码非 0。 */
int cli_cmd_status(int argc, char *argv[]);

/* 0.1.21 B-3：加速器能力快照（单行 JSON）。doctor GPU 段据此区分
 * 无 GPU / GPU 在但驱动不可用 / GPU 可用，并打印降级原因。 */
int cli_cmd_gpu(int argc, char *argv[]);

/* 0.1.21 §33.2 #5：熔断读数（单行 JSON 或人读行），doctor 熔断段数据源。 */
int cli_cmd_breakers(int argc, char *argv[]);

/* 0.1.21 D-2：密钥装配引导（选行 → 写 secrets.env → llm.probe 立即验证）。
 * 返回 0 成功、2 失败；中途取消不落盘。 */
int cli_cmd_key(int argc, char *argv[]);

/* Chat history buffer (defined in cli_chat.c) */
extern char *g_history_roles[CLI_HISTORY_MAX_MSGS];
extern char *g_history_contents[CLI_HISTORY_MAX_MSGS];
extern char *g_history_reasonings[CLI_HISTORY_MAX_MSGS];
extern size_t g_history_count;

/* Command table (defined in airy_cli_cmdline.c; enumerated by cmd_help in
 * cli_cmds.c and by TUI Tab completion) */
extern const cli_command_t CLI_COMMANDS[];
size_t cli_commands_count(void);

/* 命令词匹配（airy_cli_cmdline.c，社区反馈②）：命令词 = 首个空格前
 * token（CLI_CMD_TOK_MAX 截断）。cli_cmd_exact 精确命中；cli_cmd_prefix
 * 统计前缀候选并在唯一命中时带回表项；cli_dispatch_command 按精确 →
 * 唯一前缀 → 歧义列候选分发。cli_cmd_token 从任意输入截出命令词。 */
#define CLI_CMD_TOK_MAX 64
const cli_command_t *cli_cmd_exact(const char *tok);
int cli_cmd_prefix(const char *tok, const cli_command_t **out);
void cli_cmd_token(const char *input, char *tok, size_t cap);
/* 前缀候选并列时列出到 stdout（分发侧与 /help <cmd> 共用同一形态） */
void cli_cmd_list(const char *tok);

/* 命令分发与参数解析（airy_cli_cmdline.c；main.c 主循环调用）：
 * cli_dispatch_command 匹配 /name，未命中返回 0 以便落回普通输入；
 * cli_parse_args 返回 0=继续启动，1=已输出版本/帮助（正常终止），
 * 2=参数错误。 */
int cli_dispatch_command(const char *input, void *ctx);
int cli_parse_args(int argc, char *argv[], const char **out_print_prompt);

/* 清空本地对话历史视图（/clear 与新建会话共用）。 */
void cli_history_clear(void);

/* 会话恢复视图装配（cli_chat_session.c，0.1.17 R5-G5）：--continue/--resume
 * 启动时读一次 mem.recent（会话权威在 mem_d）还原为 g_history_*，前端不落
 * 任何本地会话状态。cli_history_capacity 为消息预算 SSoT（cli_chat_history.c），
 * 恢复时按"每记录最多展开两条消息"的保守口径裁剪。 */
void cli_session_restore(void);
/* N4 会话存活：后端重启后先清空本地视图再按 mem.recent 重装，
 * 避免持久化记录与既有历史重复（cli_live 的 stale 重建入口）。 */
void cli_session_rebind(void);
/**
 * 本进程会话标识（惰性生成，sess_ 前缀）。记忆写入的 metadata.conv 与
 * --continue 恢复的过滤键共用同一值；续写时会改写为上次 CLI 会话标识。
 */
const char *cli_session_conv(void);
size_t cli_history_capacity(void);
/* 2.5.x 意图分辨：纯字符串启发式（consult > task > chat 三级优先），
 * 返回 1=task / 0=chat / -1=未命中（路由裁决统一在 agent_d） */
int cli_classify_heuristic(const char *input);
/* 0 = 本轮拿到回复并完成渲染；-1 = 上游失败/取消，无回复可交付。
 * -p 模式据此决定进程退出码，脚本才能判定这一轮是否成功。 */
/* B-1/B-2：计费展示口径 SSoT，所有回合出口（chat / task / 蓝图快速路径）
 * 共用；返回 1 = buf 写入非空指标，0 = 本回合无消耗 */
int cli_chat_usage_metrics(char *buf, size_t n);

/* ===== cli_chat.c 域拆分（2026-08-27：2040 行 → 6 个职责模块） ===== */

/* cli_chat_usage.c：对话轮 token/费用统计与思考链累计/清零 */
#define CLI_CHAT_REASONING_MAX_BYTES (128 * 1024) /* 单回合思考链累积上限（S-04） */
void cli_chat_usage_add(const llm_response_t *resp);
void cli_chat_usage_reset(void);
void cli_chat_reasoning_add(const char *reasoning);
const char *cli_chat_reasoning_peek(void);

/* cli_chat_memory.c：对话记忆注入/写回（gateway mem_d 优先，L1 回退） */
void cli_chat_mem_inject_system(const char *input, char *out_buf, size_t out_size);
void cli_chat_mem_record(const char *input, const char *reply);
/* 轮次标注（0.1.21 B1）：mem.write 的 metadata.tags 标注 turn:N，恢复会话时
 * 按读回记录回填计数，使 --continue 后的续写轮次与历史单调衔接。 */
void cli_chat_mem_turn_note(unsigned long turn);

/* cli_chat_history.c：历史缓冲 / 错误描述 / 系统提示词 */
const char *cli_chat_err_desc(int err);
void cli_history_add(const char *role, const char *content, const char *reasoning);
const char *cli_system_prompt_now(void);
#define AIRY_REASONING_LOG_MAX_BYTES (4 * 1024 * 1024) /* 思考链日志轮转阈值（S-04） */
void cli_chat_reasoning_persist(const char *text);

/* cli_chat_tools.c：聊天工具回路（schema / 消息缓冲 / 工具执行 / 工具轮） */
#define CLI_CHAT_TOOL_MAX_ROUNDS 8
#define CLI_CHAT_TOOL_RESULT_CAP 12000 /* 单工具结果回填模型的最大字节数 */
typedef struct {
    llm_message_t *msgs;
    size_t count;
    size_t cap;
    char **owned;
    size_t owned_count;
    size_t owned_cap;
} cli_chat_msgbuf_t;
extern const char *cli_chat_tools_json;
void cli_msgbuf_free(cli_chat_msgbuf_t *b);
void cli_msgbuf_push(cli_chat_msgbuf_t *b, const char *role, const char *content,
                     const char *tool_call_id, const char *tool_calls_json,
                     const char *reasoning_content);
int cli_chat_tool_round(cli_chat_msgbuf_t *b, const llm_response_t *resp);

/* 任务执行唯一通路：plan → gateway → sched_d（0.1.9 M1 1c 引擎壳化，
 * 本地 hall 降级与 sched.sock 开关已退役，失败即错误可见化）。 */
airy_err_t cli_dag_submit_remote(const airy_task_plan_t *plan, const char *task_input,
                                 const char *workspace_dir, char **out_dag_id);
/* sched.dag_status 快照（opaque; cli_dag_int.h）：一次 RPC 取回，状态面与节点面
 * 共用同一份解析结果。0.1.17 R4-① 前两条消费路径各自发一次 RPC，200ms
 * 轮询节拍下把 sched_d 打成短连接洪泛。 */
typedef struct cli_dag_snapshot cli_dag_snapshot_t;
cli_dag_snapshot_t *cli_dag_snapshot_fetch(const char *dag_id);
void cli_dag_snapshot_free(cli_dag_snapshot_t *snap);
cli_dag_poll_rc_t cli_dag_snapshot_poll(const cli_dag_snapshot_t *snap, double *out_progress,
                                        char *out_state, size_t state_cap, char **out_result);
airy_err_t cli_dag_wait_remote(const char *dag_id, char **out_result);

/* sched_d 远程 DAG 摘要条目（sched.dag_list 消费，/status 与 TUI board
 * 查询面共用；C1 新增的轻量看板枚举，0.1.9 M1-1c 查询面迁移）。 */
typedef struct {
    char dag_id[64];
    char name[96];
    char status[16];
    size_t node_count;
    size_t done;
} cli_dag_item_t;

airy_err_t cli_dag_list_remote(cli_dag_item_t *items, size_t cap, size_t *out_count);
airy_err_t cli_dag_cancel_remote(const char *dag_id);

/* Node-level progress board for remote DAGs (opaque; cli_dag_board.c). */
typedef struct cli_dag_board_s cli_dag_board_t;
cli_dag_board_t *cli_dag_node_board_create(void);
void cli_dag_node_board_destroy(cli_dag_board_t *board);
int cli_dag_node_board_tick(cli_dag_board_t *board, const cli_dag_snapshot_t *snap);

/* plan→DAG 归一 helper（cli_dag_plan.c，语义唯一真相源）：节点 handler 归一
 * （显式名优先，缺省由 agent_role 派生 "agent:<role>"）与依赖边计数，
 * 远程序列化与展示域（计划列表）共用。 */
void cli_node_handler(const airy_task_node_t *nd, char *buf, size_t cap);
size_t cli_plan_deps_count(const airy_task_plan_t *plan);

void cli_print_system_header(const char *t2, const char *t1f, const char *t1p);
void cli_print_result(const char *result);
void cli_print_plan_list(const airy_task_plan_t *plan);
void cli_board_line(const char *tag, const char *id, const char *state, double progress);

int cmd_help(const char *arg, void *ctx);
/* /task 裸命令：仅打印显式任务入口用法，带目标时由主循环转任务回合。 */
int cmd_task(const char *arg, void *ctx);
/* S-5 编排管线用户入口（cli_orch.c）：orchestrator 七阶段编排 */
int cmd_orch(const char *arg, void *ctx);

/* Dual-thinking three-model config, unified with think_d's model.yaml.
 * Priority: env AIRY_MODEL_T2/T1F/T1P > model.yaml think section >
 * model.yaml llm.model default. Outputs are NUL-terminated; an empty
 * string means "unset" (callers render "默认" or pass NULL). */
void cli_think_cfg_load(char *t2, size_t t2c, char *t1f, size_t t1fc,
                        char *t1p, size_t t1pc);

/* /orch 等待预算量子（T-19）：与 think_d 服务端同链——env
 * AIRY_THINK_TIMEOUT_MS > model.yaml think.timeout_ms > commons SSoT 缺省。 */
uint32_t cli_think_timeout_ms(void);
int cmd_clear(const char *arg, void *ctx);
int cmd_status(const char *arg, void *ctx);
int cmd_chain(const char *arg, void *ctx);
int cmd_hall(const char *arg, void *ctx);
int cmd_quit(const char *arg, void *ctx);
int cmd_tui(const char *arg, void *ctx);

#ifdef __cplusplus
}
#endif

#endif /* AIRY_CLI_INTERNAL_H */
