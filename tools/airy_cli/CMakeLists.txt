# airy_cli — AgentRT 交互式产品入口
# 依赖 coreloopthree（loop 引擎底座 / 计划类型 / 通信适配）；0.1.9 M1-1c
# 后 CLI 不再进程内持本地 work_hall/cog，任务全量经 gateway → daemon 派发。

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

if(NOT TARGET airy_coreloopthree)
    message(FATAL_ERROR "airy_cli requires airy_coreloopthree target")
endif()

# 版本号 SSoT（2.6.2 Unify Design）：唯一来源 agent-workload/VERSION，
# 由顶层 CMake 解析为 AIRY_VERSION_FILE。独立配置时回退到相同的候选链。
# VERSION 缺失或为空时 FATAL_ERROR（DT-13 大声失败），不回退硬编码版本号；
# cli_internal.h 仅保留 "0.0.0-dev" 漂移免疫回退，供未走 CMake 的独立语法检查兜底。
set(AIRY_CLI_VERSION_FILE "${AIRY_VERSION_FILE}")
if("${AIRY_CLI_VERSION_FILE}" STREQUAL "" OR NOT EXISTS "${AIRY_CLI_VERSION_FILE}")
    set(AIRY_CLI_VERSION_FILE "")
    foreach(_cli_ver_cand
            "$ENV{AIRY_RT_VERSION_FILE}"
            "${CMAKE_CURRENT_SOURCE_DIR}/../../../VERSION"
            "${CMAKE_CURRENT_SOURCE_DIR}/../../agent-workload/VERSION")
        if("${AIRY_CLI_VERSION_FILE}" STREQUAL "" AND NOT "${_cli_ver_cand}" STREQUAL ""
           AND EXISTS "${_cli_ver_cand}")
            set(AIRY_CLI_VERSION_FILE "${_cli_ver_cand}")
        endif()
    endforeach()
endif()
if("${AIRY_CLI_VERSION_FILE}" STREQUAL "" OR NOT EXISTS "${AIRY_CLI_VERSION_FILE}")
    message(FATAL_ERROR "版本 SSoT 缺失：未找到 agent-workload/VERSION")
endif()
set(AIRY_VERSION_FILE "${AIRY_CLI_VERSION_FILE}")
file(STRINGS "${AIRY_CLI_VERSION_FILE}" AIRY_CLI_VERSION_RAW LIMIT_COUNT 1)
string(STRIP "${AIRY_CLI_VERSION_RAW}" AIRY_CLI_VERSION)
if(NOT AIRY_CLI_VERSION)
    message(FATAL_ERROR "版本 SSoT 非法：${AIRY_CLI_VERSION_FILE} 为空")
endif()
message(STATUS "airy_cli version (SSoT): ${AIRY_CLI_VERSION}")

# 源/头分离布局（2026-08-19）：include/ 公共头，src/ 实现
# 2026-08-27 目录原子化：src/ 按功能域组织
#   core/ 入口与编排管线 · cmd/ 命令面 · chat/ 对话会话 · tui/ 终端界面 · render/ 渲染与展示
#   net/ 网关传输与事件流 · model/ 本地模型注册表
#   cmd/ 只放命令面向用户的编排（解析、视图、文案），传输与数据面实现
#   归 net/ 与 model/——命令面行数带（G30 T7）按 cmd+core+chat 统计，把
#   协议实现堆在 cmd/ 会挤占命令面的可读额度。

# 网关客户端 SSoT（0.1.19 §452 分层：传输在 cli_gw.c，JSON-RPC 在
# cli_gw_rpc.c，两者以 include/cli_gw_int.h 为唯一契约）。所有引用网关
# 客户端的可执行目标一律展开此变量，禁止只链其中一半。
# 0.1.21 G24：失败载荷可读化自 cli_gw_rpc.c 拆出 cli_gw_fail.c（同一契约面）；
# 建连与请求报文搬运自 cli_gw.c 拆出 cli_gw_io.c（同一契约面）。
set(CLI_GW_SRCS
    src/cmd/cli_gw.c
    src/net/cli_gw_io.c
    src/net/cli_gw_rpc.c
    src/net/cli_gw_fail.c
)

# 0.1.21 D-15 事件流出口：帧编码/桥接/输入面/会话循环 + SSE 传输。
# 单独成组是因为只有可消费 NDJSON 的目标才需要它，避免所有网关客户端
# 目标被 SSE 解码器拖重。
set(CLI_EV_SRCS
    src/core/cli_ev.c
    src/core/cli_ev_frame.c
    src/core/cli_ev_bridge.c
    src/core/cli_ev_in.c
    src/core/cli_ev_query.c
    src/core/cli_ev_turn.c
    src/net/cli_gw_sse.c
)

add_executable(airy_cli
    src/core/main.c
    # 0.1.21 G24：入口启动阶段（终端装配/模型页头/网关探针/自愈/日志落盘）
    src/core/airy_cli_boot.c
    # main.c 域拆分（2026-08-27：1930 行 → 3 个职责模块）
    src/core/airy_cli_pipeline.c
    src/core/airy_cli_exec.c
    # main.c 二轮拆分（2026-08-27：893 行 → 3 个职责模块）
    src/core/airy_cli_cmdline.c
    src/core/airy_cli_taskflow.c
    # 0.1.17 R5-G6 入口唯一化：TUI 前端子进程唯一入口（--tui 模式 / /tui 切换）
    src/core/airy_cli_frontend.c
    # daemon_cmds.c 域拆分（2026-08-27：1480 行 → 3 个命名空间模块）
    src/cmd/airy_cli_cmd_system.c
    # 0.1.21 G24：/rpc 解析与 /stats 分层视图各独立成件（命令契约不变）
    src/cmd/cli_cmd_rpc.c
    src/cmd/cli_cmd_stats.c
    # 0.1.19 §458：进程生命周期与自愈协调自 cmd_system 拆出（910 → 两件）
    src/cmd/cli_daemon_lifecycle.c
    src/cmd/airy_cli_cmd_cognition.c
    src/cmd/airy_cli_cmd_capability.c
    # 0.1.17 R5-G4 审批视图：tool.pending 只读视图 + tool.approve 决议回传
    src/cmd/airy_cli_cmd_approval.c
    # 0.1.21 D-9：作业历史审计视图（tool.jobs / tool.job）
    src/cmd/airy_cli_cmd_jobs.c
    # 0.1.21 A-7：模型连接表自检视图（doctor 的 key 三态判据来源）
    src/cmd/cli_models.c
    # 0.1.21 D-6：本地模型注册表 list/use/remove（与 airy-local 同数据面）
    src/model/cli_model_store.c
    src/model/cli_model_yaml.c
    src/model/cli_model_reg.c
    # 0.1.21 D-2：密钥装配引导（写 secrets.env 后经 llm.probe 立即验证）
    src/cmd/cli_key.c
    src/cmd/cli_secret.c
    # 0.1.21 B-3：加速器能力快照（doctor 的 GPU 段与降级原因来源）
    src/cmd/cli_gpu.c
    # 0.1.21 §33.2 #5：熔断读数（/daemon(s) 附加行与 doctor 熔断段同源）
    src/cmd/cli_brk.c
    # cli_chat.c 域拆分（2026-08-27：2040 行 → 6 个职责模块）
    src/chat/cli_chat_usage.c
    src/chat/cli_chat_memory.c
    src/chat/cli_chat_history.c
    src/chat/cli_chat_tools.c
    # 0.1.21 G24：过程直印与回合编排自 cli_chat_tools.c 拆出（回路契约不变）
    src/chat/cli_chat_tool_view.c
    src/chat/cli_chat_tool_round.c
    # 0.1.17 R5-G5 会话视图：--continue/--resume 读 mem.recent 装配 g_history_*
    src/chat/cli_chat_session.c
    src/cmd/cli_classify.c
    # M5-4 §266：cli_think.c 归位 core 域（远端两段式 P-A 主链是引擎壳
    # 机制，非渲染职责；render 域仅保留展示模块）
    src/core/cli_think.c
    # 0.1.21 D-8：超时阶梯（rpc/tool.sync/tool.async/think）与 model.yaml
    # 子集读取，think 与各 RPC 调用点共用同一真相源
    src/core/cli_cfg.c
    # 0.1.21 D-15：单调时钟（事件流/SSE/存活节拍共用，机制件独立于渲染域）
    src/core/cli_clock.c
    src/core/cli_timeout.c
    src/core/cli_dag.c
    # 0.1.21 G24：计划装配与节点看板自 cli_dag.c 拆出（协议面契约不变）
    src/core/cli_dag_plan.c
    src/core/cli_dag_board.c
    src/cmd/cli_cmds.c
    # 0.1.21 G24：/chain 与 /hall 的视图/审计自 cli_cmds.c 拆出
    src/cmd/cli_cmd_chain.c
    # 0.1.21 P0-4：status 自证面（bin 绝对路径/版本/实测 sha256）
    src/cmd/cli_status.c
    # cli_render.c：渲染域唯一机制件（0.1.19 M5-3：直印化后体验渲染三件
    # cli_display/cli_banner/airy_cli_output 活代码收编于此，全部清退）
    src/render/cli_render.c
    # 0.1.21：静态计划列表（拓扑排序 + 逐节点两行渲染）与单行看板
    # （状态样式 + 进度条）整件迁出，机制件只留输出原语、色门与状态辅助
    src/render/cli_render_plan.c
    src/render/cli_render_board.c
    src/core/cli_term.c
    # 0.1.21：主题探测与配色序列整件迁出，终端件只留能力、尺寸、光标与守卫
    src/core/cli_theme.c
    # P1-6 / IS-14（0.1.21）：C 侧行式 TUI 套件（src/tui/*）已退役，交互
    # 宿主统一为 Rust TUI（agentrt-tui）。删去的 9 个 .c 覆盖旧全屏引擎、
    # 键解析、输入/补全/历史/输入法与行式 readline；降级路径改用终端
    # canonical 模式 fgets（见 main.c cli_read_tty）。
    # S-5 编排管线：/orch 命令（orchestrator 七阶段流程编排）
    src/core/cli_orch.c
    # 架构约束（2026-08-25）：统一网关客户端（所有客户端必须经 gateway 派发）
    ${CLI_GW_SRCS}
    # 0.1.21 D-15：事件流出口（--events ndjson）
    ${CLI_EV_SRCS}
    # 0.1.19 N4：会话存活节拍（代次比对 + stale 重建）
    src/cmd/cli_live.c
)

# 链接模式：库序即成员级 DAG 拓扑序，单遍左到右解析完备；
# cognition<->coreloopthree 静态库环由 cognition 目标的显式声明托管。
# m（libm）仅在非 MSVC 平台存在；uuid 按下方 WIN32/UNIX 平台分支处理。
# 0.1.9 C2e（M1-1c 后链接收敛，2026-09-02 实测）：airy_cognition /
# airy_taskflow / svc_common 已无符号引用（本地 cog 装配与本地 DAG 适配
# 退役，全量经 gateway 派发），从链接集移除；chat 经 llm/tool service
# 客户端（llm_response_*/tool_approval_*），二者保留。
# 0.1.16 B2（CLI 进程内 corekern 收回，2026-09-14 裁决）：airy_atoms（微
# 核心）从链接集移除——CLI 是 gateway 纯客户端，任务/查询/规划全量经
# gateway → daemon 派发，进程内不再实例化微内核（airy_init() 已摘除）。
# 0.1.19 §250 fan 收敛：airy_tool_service 边删除——逐边真值表实测该归档
# 对本目标 pulls=0（零成员拉取、零符号需求）；tool 能力全经 gateway 派发。
if(TARGET airy_llm_service)
    target_link_libraries(airy_cli PRIVATE
        airy_coreloopthree
        airy_llm_service
        airy_core
        airy_memory
        airy_common
    )
    target_link_libraries(airy_cli PRIVATE Threads::Threads)
    if(NOT MSVC)
        target_link_libraries(airy_cli PRIVATE m)
    endif()
else()
    target_link_libraries(airy_cli PRIVATE
        airy_coreloopthree
        airy_core
        airy_memory
    )
endif()

# 链接面门禁采集（白名单路径由 airy_linkgate.cmake 单点定义）：airy_cli
# 已登记于 cmake/link-whitelist.txt，采集后其链接清单进入构建期门禁，与发布
# 门禁 P4 的机制符号 nm 扫描构成链接面双判据。
airy_linkgate_collect(airy_cli)

# 继承 coreloopthree 的 cJSON 能力
if(AIRY_HAS_CJSON)
    target_compile_definitions(airy_cli PRIVATE AIRY_HAS_CJSON=1)
    if(TARGET cJSON OR TARGET cjson)
        target_link_libraries(airy_cli PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
    endif()
    if(AIRY_CJSON_INCLUDE_DIRS)
        target_include_directories(airy_cli PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
    endif()
    if(AIRY_CJSON_LIBRARIES)
        target_link_libraries(airy_cli PRIVATE ${AIRY_CJSON_LIBRARIES})
    endif()
endif()

# include 路径（本工具 include/ + coreloopthree 同源；相对路径自本目录
# tools/airy_cli 起算，源码树为 agentrt/tools/airy_cli → ../../）
set(CLI_INC_DIRS
    ${CMAKE_CURRENT_SOURCE_DIR}/include
    # 2026-08-27 目录原子化：src/ 子目录供跨域裸名 include 解析
    ${CMAKE_CURRENT_SOURCE_DIR}/src/core
    ${CMAKE_CURRENT_SOURCE_DIR}/src/cmd
    ${CMAKE_CURRENT_SOURCE_DIR}/src/chat
    ${CMAKE_CURRENT_SOURCE_DIR}/src/render
    ${CMAKE_CURRENT_SOURCE_DIR}/src/net
    ${CMAKE_CURRENT_SOURCE_DIR}/src/model
    ${CMAKE_CURRENT_SOURCE_DIR}/../../atoms/coreloopthree/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../../atoms/taskflow/include
    # 0.1.16 B2/B4（include 面收口）：corekern include 路径已摘除——CLI
    # 不再引用 atoms/corekern 任何头文件（airy_rt.h/task.h 均已替换为
    # commons airy_types.h / coreloopthree cognition.h）。
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/memory
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/string
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/logging
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/error
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/sync
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/ipc
    # SD 契约头经 coreloopthree PUBLIC 链 airy_ipc_ops 传播解析
    # airy_dirent.h 等 POSIX 兼容头（Windows MSVC 下无 dirent.h，走
    # FindFirstFileA 实现；#112 实证 cmd_system/tui_complete C2065）
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/compat
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/utils/config_unified
    ${CMAKE_CURRENT_SOURCE_DIR}/../../commons/platform/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../../daemons/llm_d/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../../daemons/tool_d/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../../daemons/common/include
    ${CUPOLAS_SRC_DIR}/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../../atoms/memory
    ${CMAKE_CURRENT_SOURCE_DIR}/../../atoms/memory/src
)
target_include_directories(airy_cli PRIVATE ${CLI_INC_DIRS})
target_compile_definitions(airy_cli PRIVATE AIRY_CLI_VERSION="${AIRY_CLI_VERSION}")

if(WIN32)
    target_link_libraries(airy_cli PRIVATE ws2_32)
endif()

install(TARGETS airy_cli RUNTIME DESTINATION bin)
# P1-6：内置拼音词典随 Rust TUI 共享（磁盘只读，运行期查找路径不变）。
# 词典原置于 src/tui/ime/data，随旧 C TUI 退役迁至 data/。
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/data/airy_ime.dat
        DESTINATION share/agentrt/ime)

# 2.5.x 意图分辨启发式单测（纯函数，独立于 LLM/daemon）
if(BUILD_TESTS)
    # 社区反馈②：命令分发匹配行为（精确/唯一前缀/多义拒绝/落回）。
    # 命令实现以 cli_cmd_stubs.c 桩承接链接面，避免拖入 cli_cmds.c 的
    # render/RPC 依赖树；quit/tui 桩保留 ctx 副作用供断言分发去向。
    add_executable(test_cli_cmdline tests/test_cli_cmdline.c tests/cli_cmd_stubs.c
                   tests/cli_test_globals.c src/core/airy_cli_cmdline.c
                   src/core/cli_timeout.c src/core/cli_cfg.c)
    target_include_directories(test_cli_cmdline PRIVATE ${CLI_INC_DIRS})
    target_link_libraries(test_cli_cmdline PRIVATE airy_coreloopthree airy_common)
    add_test(NAME cli_cmdline_dispatch COMMAND test_cli_cmdline)

    # 0.1.21 补丁：带值选项的端到端回归。--events/--timeout 曾在解析层被当成
    # 终止码，进程零输出、rc=0 静默退出；上面的单测只锁 cli_parse_args 的
    # 返回值，这里补一条真正拉起二进制的判据（无网关时应出 run_end 失败帧）。
    add_test(NAME cli_bin_events_silent
             COMMAND ${CMAKE_COMMAND} -DCLI=$<TARGET_FILE:airy_cli>
                     -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/cli_bin_events.cmake)

    # P1-6：内置拼音词典加载/查询的 C 侧实现随旧 TUI 退役；词典格式与
    # 查询语义由 sdk/tui（Rust）的 ime 模块单测承接（ime_loads_dict_from_source_tree）。

    add_executable(test_cli_classify tests/test_cli_classify.c src/cmd/cli_classify.c)
    target_include_directories(test_cli_classify PRIVATE ${CLI_INC_DIRS})
    target_compile_definitions(test_cli_classify PRIVATE AIRY_HAS_CJSON=1)
    # 借 coreloopthree 的 interface include（types.h 等传递依赖）——
    # cli_classify.c 无外部符号引用，静态库按需抽取，无重链接负担。
    target_link_libraries(test_cli_classify PRIVATE airy_coreloopthree)
    add_test(NAME cli_classify_heuristic COMMAND test_cli_classify)

    # 0.1.21 D-8：超时阶梯单测——四档缺省由预算树派生、env/yaml/--timeout
    # 覆盖优先级、客户端上限低于服务端下限时向上钳制。纯函数，不触网关。
    add_executable(test_cli_timeout tests/test_cli_timeout.c
                   src/core/cli_timeout.c src/core/cli_cfg.c)
    target_include_directories(test_cli_timeout PRIVATE ${CLI_INC_DIRS})
    target_link_libraries(test_cli_timeout PRIVATE airy_common)
    add_test(NAME cli_timeout_tiers COMMAND test_cli_timeout)

    # 0.1.16 审计 E2E：cli_gw 统一网关客户端（JSON-RPC over HTTP POST）
    # 端到端往返——本进程内 mock HTTP/1.1 服务端 + 真实 loopback socket，
    # 覆盖端点发现/调用往返/失败分诊/取消/可达性（12 用例）。cli_gw.c 仅
    # 经宏展开引用 airy_common 的 airy_malloc/airy_log_write 等符号。
    #
    # P25 模式（与 daemons 全树 Windows 中央关闭同策略；2026-09-14 windows
    # 腿实证 C1083 后补门）：mock 服务端直引 POSIX 头面（arpa/inet.h /
    # netinet/in.h / sys/socket.h / unistd.h）并以 pthread 起服务线程，
    # MSVC 无对应头与线程垫片（commons/utils/compat 只垫 unistd/netdb/
    # dirent，无 pthread shim），移植无低成本路径。覆盖由 POSIX 腿
    # （linux/macos）保障；Windows 侧只跑可移植的 cli_classify_heuristic。
    if(NOT WIN32)
        add_executable(test_cli_gw tests/test_cli_gw.c tests/cli_test_globals.c
                       ${CLI_GW_SRCS})
        target_include_directories(test_cli_gw PRIVATE ${CLI_INC_DIRS})
        # AIRY_COMPLIANCE_IMPL：测试 TU 的 mock 服务端使用裸 memset/sscanf/free，
        # 需豁免全局 banned_functions.h 毒化（与 gateway/tests 同策略）。
        target_compile_definitions(test_cli_gw PRIVATE AIRY_HAS_CJSON=1 AIRY_COMPLIANCE_IMPL)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_gw PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_gw PRIVATE airy_common Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_gw PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_gw PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_gw_e2e COMMAND test_cli_gw)
    endif()

    # B-1/B-2：回合计费展示口径 SSoT（cli_chat_usage_metrics）。AIRY_GATEWAY_URL
    # 指向已关闭端口，令 llm.get_stats 必失败，从而走"回退本轮 chat 累计"路径
    # ——该路径的累计字段即厂商 usage 字段，可逐项断言映射关系。
    if(NOT WIN32)
        add_executable(test_cli_usage tests/test_cli_usage.c tests/cli_test_globals.c
                       src/chat/cli_chat_usage.c ${CLI_GW_SRCS})
        target_include_directories(test_cli_usage PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_usage PRIVATE AIRY_HAS_CJSON=1)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_usage PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_usage PRIVATE airy_coreloopthree airy_common
                                                     Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_usage PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_usage PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_chat_usage COMMAND test_cli_usage)
    endif()

    # 0.1.21 D-15：事件流出口单测（帧编码/续传/截断/chunked/SSE 行）。
    # 以内存 sink 替换输出写面（非桩：被替换的是 I/O 目标，编码逻辑全真跑）。
    add_executable(test_cli_ev tests/test_cli_ev.c tests/cli_test_globals.c
                   ${CLI_EV_SRCS} ${CLI_GW_SRCS} src/core/cli_clock.c
                   src/core/cli_timeout.c src/core/cli_cfg.c)
    target_include_directories(test_cli_ev PRIVATE ${CLI_INC_DIRS})
    target_compile_definitions(test_cli_ev PRIVATE AIRY_HAS_CJSON=1)
    if(AIRY_CJSON_INCLUDE_DIRS)
        target_include_directories(test_cli_ev PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
    endif()
    target_link_libraries(test_cli_ev PRIVATE airy_coreloopthree airy_common
                                               Threads::Threads)
    if(TARGET cJSON OR TARGET cjson)
        target_link_libraries(test_cli_ev PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
    elseif(AIRY_CJSON_LIBRARIES)
        target_link_libraries(test_cli_ev PRIVATE ${AIRY_CJSON_LIBRARIES})
    endif()
    add_test(NAME cli_ev_frames COMMAND test_cli_ev)
    # 10k 帧压测在 1s 内收口；超时只用于截断异常挂起，不作为性能判据。
    set_tests_properties(cli_ev_frames PROPERTIES TIMEOUT 120)

    # 0.1.17 R5-G4：审批面（/pending 只读视图 + /approve 决议回传）端到端——
    # mock 网关承接出站派发，断言 tool.approve 的 request_id/decision 逐字
    # 抵达、本地自检不出站、pending 三形态解析容错。与 cli_gw_e2e 同策略
    # （mock 服务端直引 POSIX 头面 + pthread），Windows 腿不参与。
    # 0.1.19 M5-3：cli_render.c 收编后经 cli_internal.h 依赖 cognition.h
    # （→ corekern airy_rt.h），链接面对齐 test_cli_usage（coreloopthree
    # 传递 usage requirements 承载解析链）。
    if(NOT WIN32)
        # N-9：事件面裁决桥接（cli_ev_in 的 confirm→tool.approve）与审批命令
        # 同目标验证——mock 网关是唯一出站断言面，CLI_EV_SRCS 全量编入。
        add_executable(test_cli_approval tests/test_cli_approval.c
                       tests/cli_test_globals.c
                       src/cmd/airy_cli_cmd_approval.c ${CLI_GW_SRCS}
                       ${CLI_EV_SRCS}
                       src/render/cli_render.c src/core/cli_clock.c src/core/cli_dag.c src/core/cli_dag_plan.c src/core/cli_dag_board.c
                       src/render/cli_render_plan.c src/render/cli_render_board.c
                       src/core/cli_term.c
                       src/core/cli_theme.c
                       src/core/cli_timeout.c src/core/cli_cfg.c)
        target_include_directories(test_cli_approval PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_approval PRIVATE AIRY_HAS_CJSON=1 AIRY_COMPLIANCE_IMPL)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_approval PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_approval PRIVATE airy_coreloopthree airy_common
                                                        Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_approval PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_approval PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_approval_e2e COMMAND test_cli_approval)
    endif()

    # 0.1.17 R5-G5：--continue/--resume 会话恢复视图端到端——mock 网关承接
    # mem.recent，断言出站 limit 与消息预算同源、权威新→旧倒序回放得旧→新、
    # 整轮线格式拆分为 user/assistant（reasoning 保留）、metadata.role 单条
    # 还原、成对 FIFO 裁剪不超预算、不可达/不可解析降级不崩溃。与
    # cli_approval_e2e 同策略（mock 服务端直引 POSIX 头面 + pthread），
    # Windows 腿不参与。此处链接真实的 cli_chat_history.c：装配结果直接写
    # g_history_*，历史缓冲语义必须是被测实现本体，不用测试替身。
    if(NOT WIN32)
        add_executable(test_cli_session tests/test_cli_session.c
                       tests/cli_test_globals.c
                       src/chat/cli_chat_session.c src/chat/cli_chat_history.c
                       src/chat/cli_chat_memory.c
                       ${CLI_GW_SRCS} src/render/cli_render.c src/core/cli_clock.c
                       src/render/cli_render_plan.c src/render/cli_render_board.c
                       src/core/cli_dag.c src/core/cli_dag_plan.c src/core/cli_dag_board.c src/core/cli_term.c src/core/cli_theme.c)
        target_include_directories(test_cli_session PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_session PRIVATE AIRY_HAS_CJSON=1 AIRY_COMPLIANCE_IMPL)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_session PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_session PRIVATE airy_coreloopthree airy_common
                                                       Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_session PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_session PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_session_restore COMMAND test_cli_session)
    endif()

    # 0.1.19 N1：L2 呈现层错误文案分诊——transport/policy/config/internal
    # 必须各自成句，网关原文优先且一次性消费。与 cli_approval_e2e 同源集，
    # 仅替换测试 TU；Windows 腿随 cli_gw 的 POSIX mock 策略一致不参与。
    if(NOT WIN32)
        add_executable(test_cli_errdesc tests/test_cli_errdesc.c
                       tests/cli_test_globals.c
                       ${CLI_GW_SRCS} src/render/cli_render.c src/core/cli_clock.c
                       src/render/cli_render_plan.c src/render/cli_render_board.c
                       src/core/cli_dag.c src/core/cli_dag_plan.c src/core/cli_dag_board.c src/core/cli_term.c src/core/cli_theme.c)
        target_include_directories(test_cli_errdesc PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_errdesc PRIVATE AIRY_HAS_CJSON=1 AIRY_COMPLIANCE_IMPL)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_errdesc PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_errdesc PRIVATE airy_coreloopthree airy_common
                                                        Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_errdesc PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_errdesc PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_errdesc_unit COMMAND test_cli_errdesc)
    endif()

    # 0.1.21 C-2：空计划独立用例——零节点计划必须报 AIRY_ERR_PLAN_EMPTY，
    # 不得再被映射为「内存不足」。装配期即返回，不依赖网关。
    if(NOT WIN32)
        add_executable(test_cli_plan_empty tests/test_cli_plan_empty.c
                       tests/cli_test_globals.c
                       ${CLI_GW_SRCS} src/render/cli_render.c src/core/cli_clock.c
                       src/render/cli_render_plan.c src/render/cli_render_board.c
                       src/core/cli_dag.c src/core/cli_dag_plan.c src/core/cli_dag_board.c src/core/cli_term.c src/core/cli_theme.c)
        target_include_directories(test_cli_plan_empty PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_plan_empty PRIVATE AIRY_HAS_CJSON=1 AIRY_COMPLIANCE_IMPL)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_plan_empty PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_plan_empty PRIVATE airy_coreloopthree airy_common
                                                          Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_plan_empty PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_plan_empty PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_plan_empty_unit COMMAND test_cli_plan_empty)
    endif()

    # 0.1.19 N4：会话存活节拍端到端——mock 网关驱动 /health 代次与服务
    # health_check，覆盖基线不误判、代次重建恰一次、down→up 兜底、超时
    # 不改视图且不污染业务诊断、网关断连后凭代次重建、AIRY_CLI_LIVE_MS=0
    # 零请求。与 cli_gw_e2e 同策略（POSIX mock + pthread），Windows 不参与。
    if(NOT WIN32)
        add_executable(test_cli_live tests/test_cli_live.c
                       tests/cli_test_globals.c
                       src/cmd/cli_live.c ${CLI_GW_SRCS}
                       src/render/cli_render.c src/core/cli_clock.c src/core/cli_dag.c src/core/cli_dag_plan.c src/core/cli_dag_board.c
                       src/render/cli_render_plan.c src/render/cli_render_board.c
                       src/core/cli_term.c src/core/cli_theme.c)
        target_include_directories(test_cli_live PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_live PRIVATE AIRY_HAS_CJSON=1 AIRY_COMPLIANCE_IMPL)
        if(AIRY_CJSON_INCLUDE_DIRS)
            target_include_directories(test_cli_live PRIVATE ${AIRY_CJSON_INCLUDE_DIRS})
        endif()
        target_link_libraries(test_cli_live PRIVATE airy_coreloopthree airy_common
                                                      Threads::Threads)
        if(TARGET cJSON OR TARGET cjson)
            target_link_libraries(test_cli_live PRIVATE $<IF:$<TARGET_EXISTS:cJSON>,cJSON,cjson>)
        elseif(AIRY_CJSON_LIBRARIES)
            target_link_libraries(test_cli_live PRIVATE ${AIRY_CJSON_LIBRARIES})
        endif()
        add_test(NAME cli_live_e2e COMMAND test_cli_live)
    endif()

    # 0.1.21 D-6：本地模型注册表子命令——真实临时 AIRY_HOME 下验证
    # use 校验+原子写、remove 默认 dry-run / 未确认不删 / 引用拒绝 /
    # --force 生效，以及声明片段只改本实例键（第二实例声明保留）。
    if(NOT WIN32)
        add_executable(test_cli_model_reg tests/test_cli_model_reg.c
                       tests/cli_test_globals.c src/model/cli_model_store.c
                       src/model/cli_model_yaml.c src/model/cli_model_reg.c)
        target_include_directories(test_cli_model_reg PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_model_reg PRIVATE AIRY_COMPLIANCE_IMPL)
        target_link_libraries(test_cli_model_reg PRIVATE airy_coreloopthree
                                                            airy_common
                                                            Threads::Threads)
        add_test(NAME cli_model_reg_unit COMMAND test_cli_model_reg)
    endif()

    # 0.1.21 D-2：密钥装配引导——临时 AIRY_HOME 下验证行选择、变量位映射
    # （声明 api_key_env / MODEL_<N>_API_KEY）、原子写替换与取消不落盘。
    if(NOT WIN32)
        add_executable(test_cli_key tests/test_cli_key.c
                       tests/cli_test_globals.c src/cmd/cli_key.c
                       src/cmd/cli_secret.c
                       src/core/cli_cfg.c)
        target_include_directories(test_cli_key PRIVATE ${CLI_INC_DIRS})
        target_compile_definitions(test_cli_key PRIVATE AIRY_COMPLIANCE_IMPL)
        target_link_libraries(test_cli_key PRIVATE airy_coreloopthree
                                                    airy_common
                                                    Threads::Threads)
        add_test(NAME cli_key_unit COMMAND test_cli_key)
    endif()
endif()
