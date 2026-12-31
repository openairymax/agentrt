# airy_linkgate.cmake —— 模块链接白名单构建期门禁（M1-1b，2026-09-02）
#
# 架构约束（0.1.9 方案 §2.2）："认知引擎只对 think_d 暴露服务面"——
# gateway 系目标禁链 coreloopthree/cognition。本模块把该事实固化为
# 构建期断言：
#   - cmake/link-whitelist.txt（单一权威）声明 目标 -> 允许库；
#     其路径由本模块以 CMAKE_SOURCE_DIR 单点定义（SSoT），调用点
#     零路径知识。该文件是本地策略输入、不随仓分发：缺失时告警并整体
#     停用本门禁（AIRY_LINKGATE_DISABLED），放回文件即恢复 fail-closed
#   - 各 CMakeLists 在目标定义后调用 airy_linkgate_collect() 收集目标
#     实际链接（get_target_property LINK_LIBRARIES），configure 期写入
#     ${CMAKE_BINARY_DIR}/linkgate/<target>.links.txt
#   - airy_depgraph 配置完成后调用 airy_linkgate_install_checks() 为每个
#     已登记目标创建构建期门禁 target（ALL 依赖）：airy_depgraph
#     --links <whitelist> --actual <links>，越权/未登记项目库即
#     fail-closed（退出码 2 阻断构建）
#
# 延迟安装原因：airy_depgraph target 在顶层 tools 仓（0.1.19 M5-3 迁出；
# v0.1.4 由 devtools 更名）定义，经跨仓 add_subdirectory 载入
# （晚于 daemons/gateway 子目录），add_dependencies(ALL ...) 要求
# 被依赖 target 已存在，故拆分 collect/install 两阶段。

# 已登记目标名列表（INTERNAL cache 跨目录共享）
# 每次 include 先重置：cache 值跨 configure 累积会重复追加
unset(AIRY_LINKGATE_TARGETS CACHE)
set(AIRY_LINKGATE_TARGETS "" CACHE INTERNAL "linkgate collected targets")
# 白名单单一权威源：路径知识仅此一处。CMAKE_SOURCE_DIR = agentrt 根
# （daemons/gateway 均无独立 project()，只作为子目录配置），与各调用点
# 嵌入层级无关；历史 7 调用点各自硬编码相对路径（../../、../）在此收敛
set(AIRY_LINKGATE_WHITELIST "${CMAKE_SOURCE_DIR}/cmake/link-whitelist.txt"
    CACHE INTERNAL "linkgate whitelist SSoT")
# 普通变量（非 cache）：每轮 configure 重新求值，文件放回后自动恢复判定
set(AIRY_LINKGATE_DISABLED FALSE)
if(NOT EXISTS "${AIRY_LINKGATE_WHITELIST}")
    # 白名单为本地策略输入（不随仓分发）：缺失时停用门禁而非阻断 configure，
    # 否则干净检出无法构建。放回文件后下轮 configure 自动恢复判定。
    message(WARNING
        "airy_linkgate: whitelist absent: ${AIRY_LINKGATE_WHITELIST} "
        "-- build-time link gate disabled (local-only policy input)")
    set(AIRY_LINKGATE_DISABLED TRUE)
endif()

# 收集目标实际链接并生成清单（目标定义后调用）
function(airy_linkgate_collect TARGET_NAME)
    if(NOT TARGET ${TARGET_NAME})
        message(FATAL_ERROR "airy_linkgate_collect: target '${TARGET_NAME}' not defined yet")
    endif()

    get_target_property(_link_list ${TARGET_NAME} LINK_LIBRARIES)
    set(_clean "")
    if(_link_list)
        foreach(_l IN LISTS _link_list)
            # 过滤生成器表达式（$<TARGET_OBJECTS:...>）、链接器原始
            # 选项（-Wl 前缀）与空项；系统库留待 airy_depgraph 判定
            if(_l MATCHES "^\\$<" OR _l MATCHES "^-Wl" OR _l STREQUAL "")
                continue()
            endif()
            list(APPEND _clean "${_l}")
        endforeach()
    endif()

    set(_out "${CMAKE_BINARY_DIR}/linkgate/${TARGET_NAME}.links.txt")
    # CMake list 展开为 ';' 分隔，需转空格分隔（airy_depgraph manifest 语法）
    string(REPLACE ";" " " _clean_str "${_clean}")
    file(WRITE "${_out}" "${TARGET_NAME}: ${_clean_str}\n")
    set(_current "${AIRY_LINKGATE_TARGETS}")
    if(_current)
        set(_current "${_current};${TARGET_NAME}")
    else()
        set(_current "${TARGET_NAME}")
    endif()
    set(AIRY_LINKGATE_TARGETS "${_current}" CACHE INTERNAL "")
    airy_print_info("[LINKGATE] collected '${TARGET_NAME}' actual links -> ${_out}")
endfunction()

# 为所有已登记目标创建构建期门禁 target（airy_depgraph 定义后调用）
function(airy_linkgate_install_checks)
    if(AIRY_LINKGATE_DISABLED)
        message(STATUS "airy_linkgate: disabled (whitelist absent), no gate targets installed")
        return()
    endif()
    if(NOT AIRY_LINKGATE_TARGETS)
        return()
    endif()
    if(NOT TARGET airy_depgraph)
        message(FATAL_ERROR "airy_linkgate_install_checks: airy_depgraph target missing")
    endif()
    foreach(_t IN LISTS AIRY_LINKGATE_TARGETS)
        set(_out "${CMAKE_BINARY_DIR}/linkgate/${_t}.links.txt")
        add_custom_target(airy_linkgate_${_t}
            COMMAND airy_depgraph
                    --links "${AIRY_LINKGATE_WHITELIST}"
                    --actual "${_out}"
            DEPENDS airy_depgraph
            COMMENT "linkgate: ${_t} 链接白名单校验（禁 coreloopthree/cognition）"
            USES_TERMINAL
        )
        airy_print_ok("[LINKGATE] gate installed for '${_t}' (fail-closed, 默认参与构建)")
    endforeach()
endfunction()
