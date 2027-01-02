# AgentRT - 智能体运行时平台
# 根目录构建配置文件
# Copyright (c) 2026 SPHARX. All Rights Reserved.

cmake_minimum_required(VERSION 3.20)
# Windows 崩溃 triage（cdb）依赖 PDB：CMP0141 OLD 会忽略
# CMAKE_MSVC_DEBUG_INFORMATION_FORMAT，Release 目标不产符号，栈只剩偏移。
if(POLICY CMP0141)
    cmake_policy(SET CMP0141 NEW)
endif()
# 版本 SSoT：project() 版本号从伞仓根 VERSION 文件注入（与 gateway/commons/CLI
# 一致）。本地伞仓布局为 ../VERSION，CI 独立检出的物化布局为
# agent-workload/VERSION；两者皆缺失时直接 FATAL_ERROR（DT-13 大声失败），
# 不回退硬编码版本号——后者是"构建后才发现版本漂移"的系统性根因。
set(AIRY_VERSION_FILE "")
foreach(_ver_cand
        "$ENV{AIRY_RT_VERSION_FILE}"
        "${AIRY_RT_VERSION_FILE}"
        "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION"
        "${CMAKE_CURRENT_SOURCE_DIR}/agent-workload/VERSION")
    if("${AIRY_VERSION_FILE}" STREQUAL "" AND NOT "${_ver_cand}" STREQUAL ""
       AND EXISTS "${_ver_cand}")
        set(AIRY_VERSION_FILE "${_ver_cand}")
    endif()
endforeach()
if("${AIRY_VERSION_FILE}" STREQUAL "")
    message(FATAL_ERROR
        "版本 SSoT 缺失：未找到 ../VERSION 或 agent-workload/VERSION")
endif()
file(STRINGS "${AIRY_VERSION_FILE}" AIRY_VERSION_RAW LIMIT_COUNT 1)
string(STRIP "${AIRY_VERSION_RAW}" AIRY_VERSION_RAW)
if(NOT AIRY_VERSION_RAW MATCHES "^[0-9]+\\.[0-9]+\\.[0-9]+")
    message(FATAL_ERROR "版本 SSoT 非法：VERSION 内容 '${AIRY_VERSION_RAW}' 不符合 X.Y.Z")
endif()
string(REGEX REPLACE "([0-9.]+).*" "\\1" AIRY_VERSION_NUM "${AIRY_VERSION_RAW}")
if(NOT AIRY_VERSION_NUM)
    message(FATAL_ERROR "版本 SSoT 非法：无法从 VERSION ('${AIRY_VERSION_RAW}') 解析数字版本")
endif()
# vcpkg 依赖部署形态：默认的每目标 POST_BUILD applocal 在共享输出目录
# （如 commons/tests 多测试目标同写 Release/）下并发执行 z-applocal，
# 多个进程同时改写同名 DLL 会触发 MSB3075 "Access is denied."
# （0.1.20 发行后 windows-build 间歇红的唯一成因，无编译错误）；且它只
# 覆盖构建树，而发行包取自安装树（cmake --install 后打包），vcpkg 运行时
# DLL 从未进包（实测包内仅 8 个 MSVC 运行时 DLL）。部署是"装"的一部分、
# 不是"编"的一部分：此处关掉构建期部署，改由文末 install(SCRIPT) 在安装期
# 串行部署一次。必须在 project() 之前设置——toolchain 在 project() 时载入，
# 用 CACHE 变量压住 toolchain 内 option() 的默认值 ON。
set(VCPKG_APPLOCAL_DEPS OFF CACHE BOOL "Disable per-target build-time applocal (install-time deploy instead)")

# 纯 C 项目（全仓无 .cpp/.cc 源文件）；仅声明 C 可避免 CXX 编译器
# 缺失时（如 aarch64 交叉工具链仅装了 gcc 未装 g++）configure 失败。
project(AgentRT VERSION ${AIRY_VERSION_NUM} LANGUAGES C)

# macOS 链接：coreloopthree 以 weak 引用 MemoryRovol 闭源符号
# （rs_semantic_cache）。ELF 下未定义弱符号自动置 NULL 可链接；Mach-O
# 默认 -undefined error 会报 "Undefined symbols for architecture
# arm64"（release run #4 实证）。加 dynamic_lookup 允许弱导入运行期
# 解析（调用侧以 NULL 判空，安全降级到 bigram Jaccard P0 通路）。
if(APPLE)
    set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -Wl,-undefined,dynamic_lookup")
    set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} -Wl,-undefined,dynamic_lookup")
endif()

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_BINARY_DIR)
    message(FATAL_ERROR
        "AgentRT in-source builds are not allowed!\n"
        "Please use out-of-source build with cmake -B:\n"
        "  cmake -B ../AgentRT-build -DCMAKE_BUILD_TYPE=Release\n"
        "  cmake --build ../AgentRT-build\n"
        "  cd ../AgentRT-build && ctest --output-on-failure\n"
        "See BUILD.md for details."
    )
endif()

# 禁止在源码树内任何子目录构建
# 使用 cmake_path 进行路径前缀检测（避免 "AgentRT-build" 误匹配 "AgentRT"）
if(CMAKE_VERSION VERSION_GREATER_EQUAL "3.20")
    cmake_path(IS_PREFIX CMAKE_SOURCE_DIR "${CMAKE_BINARY_DIR}" _BAN33_IS_SUBDIR)
    cmake_path(IS_PREFIX CMAKE_BINARY_DIR "${CMAKE_SOURCE_DIR}" _BAN33_IS_SAME_OR_PARENT)
    if((NOT _BAN33_IS_SAME_OR_PARENT) AND (_BAN33_IS_SUBDIR OR CMAKE_SOURCE_DIR STREQUAL CMAKE_BINARY_DIR))
        message(FATAL_ERROR
            "AgentRT build directory MUST be outside the source tree!\n"
            "Your build directory '${CMAKE_BINARY_DIR}' is inside the source tree.\n"
            "Please use an out-of-source build directory:\n"
            "  cmake -B ../AgentRT-build -DCMAKE_BUILD_TYPE=Release\n"
            "  cmake --build ../AgentRT-build\n"
            "See BUILD.md for details."
        )
    endif()
else()
    # 旧版 CMake 回退方案：用路径分隔符防止子串误匹配
    string(FIND "${CMAKE_BINARY_DIR}/" "${CMAKE_SOURCE_DIR}/" _BAN33_BUILD_INSIDE)
    if(_BAN33_BUILD_INSIDE EQUAL 0 AND NOT CMAKE_SOURCE_DIR STREQUAL CMAKE_BINARY_DIR)
        message(FATAL_ERROR
            "AgentRT build directory MUST be outside the source tree!\n"
            "Your build directory '${CMAKE_BINARY_DIR}' is inside the source tree.\n"
            "Please use an out-of-source build directory:\n"
            "  cmake -B ../AgentRT-build -DCMAKE_BUILD_TYPE=Release\n"
            "  cmake --build ../AgentRT-build\n"
            "See BUILD.md for details."
        )
    endif()
endif()

# 设置默认构建类型
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE "Release" CACHE STRING "Build type (Debug|Release|RelWithDebInfo|MinSizeRel)" FORCE)
endif()

# 引入统一构建打印系统（彩色 + 时间戳 + 级别）
# cmake 模块归位至 agentrt 管理仓 cmake/（构建系统属
# IRON-9 [IND] 完全独立层，agentrt 与 agent-linux 各自独立，不再共享
# 伞仓直属模块；独立 clone agentrt 仓即可完整构建）
include(${CMAKE_CURRENT_SOURCE_DIR}/cmake/airy_print.cmake)

# M1-1b：模块链接白名单门禁函数（collect 阶段在 gateway 子目录配置前
# 就绪；install_checks 阶段在 airy_depgraph 配置后调用，见下文）
include(${CMAKE_CURRENT_SOURCE_DIR}/cmake/airy_linkgate.cmake)

# 项目范围选项
option(BUILD_SHARED_LIBS "Build shared libraries instead of static libraries" OFF)
option(WARNINGS_AS_ERRORS "Treat compiler warnings as errors" OFF)
option(BUILD_TESTS "Build unit tests" ON)
option(ENABLE_COVERAGE "Enable code coverage reporting" OFF)
# 生产默认 OFF：ASan/LSan/UBSan 仅用于开发与测试（CI 泄漏检测显式 ON）。
# 默认 ON 曾导致发布二进制携带 sanitizer 运行时（性能开销 2-3x、退出时
# 输出泄漏报告、TUI 构建因库被判定 ASan 插桩而拒绝链接 IME）。
# 需要检测时显式传 -DENABLE_SANITIZERS=ON。
option(ENABLE_SANITIZERS "Enable address and undefined behavior sanitizers" OFF)
option(AIRY_BUILD_ALL "Build all AgentRT components" ON)
option(AIRY_BUILD_PLUGINS "Build built-in skill plugins when ecosystem tree present" ON)
# IRON-8 生产就绪：MemoryRovol 为商业记忆增强库（L1-L4 四层记忆卷载），
# 默认启用而非显式开关。外部源缺失时 atoms/memory/memoryrovol/CMakeLists.txt
# 跳过链接，不会破坏构建。
option(AIRY_WITH_MEMORYROVOL "Build with MemoryRovol commercial memory provider" ON)
option(AIRY_COMPLIANCE_STRICT "Enable strict compliance mode (poison unsafe functions)" ON)

# 版本宏 SSoT 注入：唯一权威为根 VERSION 文件，经 add_compile_definitions
# 注入 AIRYRT_VERSION（RAW 含字母后缀，如 0.1.6a；与 AIRY_CLI_VERSION 注入
# 方式对齐），覆盖本目录及全部子目录（commons / gateway / 各 daemon）。
# commons/include/airyrt_version.h 仅保留 "0.0.0-dev" 漂移免疫回退，供未走
# CMake 的独立语法检查兜底；VERSION 缺失/非法已在文件顶部 FATAL_ERROR。
add_compile_definitions(AIRYRT_VERSION="${AIRY_VERSION_RAW}")
airy_print_ok("AIRYRT_VERSION injected from VERSION SSoT: ${AIRY_VERSION_RAW}")

# suppression 文件随 ecosystem 策略仓寄宿，落点随布局而异：本地伞仓为
# <agentrt>/../ecosystem，CI 取料为 <agentrt>/agent-workload/ecosystem。
# 缺席时留空，sanitizer 环境变量不注入 suppressions（空路径会让 LSan 报错）。
set(AIRY_LSAN_SUP "")
foreach(_eco IN ITEMS
        "${CMAKE_SOURCE_DIR}/../ecosystem"
        "${CMAKE_SOURCE_DIR}/agent-workload/ecosystem"
        "${CMAKE_SOURCE_DIR}/../../ecosystem")
    if(EXISTS "${_eco}/manager/sanitizer/lsan-suppressions")
        set(AIRY_LSAN_SUP "${_eco}/manager/sanitizer/lsan-suppressions")
        break()
    endif()
endforeach()

# CTest必须在顶级启用（在任何add_subdirectory之前）
# R-09-SEC: Strict compliance mode and tests are now independent.
# Tests MUST run under strict compliance to catch BAN violations at compile time.
# Previously, strict mode forced BUILD_TESTS=OFF, which prevented test execution
# in the default configuration. This was a design error (compliance fix).
if(BUILD_TESTS)
    if(AIRY_COMPLIANCE_STRICT)
        airy_print_ok("Tests enabled with strict compliance (AIRY_COMPLIANCE_STRICT=ON)")
    endif()
endif()
if(BUILD_TESTS)
    enable_testing()
    airy_print_info("CTest enabled at root level (before subdirectories)")
    # 为所有测试设置 sanitizer 环境变量（set(ENV{}) 不会传递给 ctest）
    if(ENABLE_SANITIZERS AND NOT MSVC)
        set(AIRY_ASAN_OPTIONS "halt_on_error=1:detect_stack_use_after_return=1:detect_leaks=1:allocator_may_return_null=1")
        set(AIRY_UBSAN_OPTIONS "halt_on_error=1:print_stacktrace=1")
        if(AIRY_LSAN_SUP)
            set(AIRY_LSAN_OPTIONS "suppressions=${AIRY_LSAN_SUP}:print_suppressions=0")
        else()
            set(AIRY_LSAN_OPTIONS "print_suppressions=0")
        endif()
    endif()
endif()

# 输出构建配置信息
airy_print_section("AgentRT v${PROJECT_VERSION} Build Configuration")
airy_print_info("Build type:       ${CMAKE_BUILD_TYPE}")
airy_print_info("Platform:         ${CMAKE_SYSTEM_NAME} (${CMAKE_SYSTEM_PROCESSOR})")
airy_print_info("Compiler:         ${CMAKE_C_COMPILER_ID} ${CMAKE_C_COMPILER_VERSION}")
airy_print_info("Shared libs:      ${BUILD_SHARED_LIBS}")
airy_print_info("Build tests:      ${BUILD_TESTS}")
airy_print_info("Compliance strict:${AIRY_COMPLIANCE_STRICT}")
airy_print_info("MemoryRovol Pro:  ${AIRY_WITH_MEMORYROVOL}")
airy_print_info("Sanitizers:       ${ENABLE_SANITIZERS}")

# 运行时库自包含（2026-08-29 社区 bug 根治：agentrt-tui/daemons 依赖
# libcjson.so.1 等非系统库，目标机无该库则 "error while loading shared
# libraries"）。全部二进制携带 $ORIGIN/../lib RUNPATH；发布打包时把
# 非系统核心 .so 随包放入 lib/，安装后无需目标机预装 cJSON/OpenSSL 等。
set(CMAKE_INSTALL_RPATH_USE_LINK_PATH FALSE)
if(APPLE)
    # dyld 不识别 $ORIGIN：可执行文件在 bin/ 里用 @executable_path/../lib，
    # 同目录内的 dylib 互相引用用 @loader_path（安装后 lib/ 内自洽）。
    set(CMAKE_BUILD_RPATH "@loader_path/../lib")
    set(CMAKE_INSTALL_RPATH "@loader_path;@executable_path/../lib")
else()
    set(CMAKE_BUILD_RPATH "$ORIGIN/../lib")
    set(CMAKE_INSTALL_RPATH "$ORIGIN/../lib")
endif()

# 传递依赖自包含（0.1.19 洁净环境 e2e 根因）：发行版 ld.so 默认生成
# DT_RUNPATH，仅对**直接依赖**生效、不传给子依赖。第三方 .so（如
# libwebsockets）自身无 RPATH 时，其子依赖（libcap 等）会落到系统路径；
# 洁净主机无该系统库即 "not found"。改用 DT_RPATH（沿依赖树传递），
# 使 $ORIGIN/../lib 覆盖整棵依赖树。Apple ld 不支持该选项，仅 Linux 启用。
if(UNIX AND NOT APPLE)
    add_link_options(-Wl,--disable-new-dtags)
endif()

# 关键路径验证：确认核心目录存在
airy_print_info("Path check: Source root = ${CMAKE_CURRENT_SOURCE_DIR}")
foreach(_dir atoms commons protocols gateway daemons heapstore)
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${_dir}")
        airy_print_ok("  ${_dir}/")
    else()
        airy_print_error("  ${_dir}/ — MISSING!")
    endif()
endforeach()

# 导出编译命令数据库（供clangd/IDE使用）
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# 全局编译选项
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# 平台特定的安全编译选项
if(MSVC)
    # MSVC安全选项
    add_compile_options(/W4 /WX- /permissive-)  # 最高警告级别，但警告不视为错误
    # _CRT_DECLARE_NONSTDC_NAMES：/std:c11 下恢复 POSIX 系声明（_access/
    # S_ISDIR 等，#116 C4013 根因；windows_preinclude.h 已同款定义，此处
    # 为叶子仓独立构建（不走 /FI 预包含）时的命令行级双保险）。
    add_compile_definitions(_CRT_SECURE_NO_WARNINGS _CRT_NONSTDC_NO_WARNINGS
                            _CRT_DECLARE_NONSTDC_NAMES=1)
    add_compile_options(/GS /sdl- /guard:cf /utf-8)  # 安全选项

    # 禁用特定警告
    add_compile_options(/wd4828)  # 文件包含在当前源字符集中无效的字符
    add_compile_options(/wd4996)  # 不安全函数警告（通过_CRT_SECURE_NO_WARNINGS处理）
    add_compile_options(/wd4255)  # 无函数原型
    add_compile_options(/wd4668)  # 未定义的宏替换为0

    # 链接器安全选项
    add_link_options(/DYNAMICBASE /NXCOMPAT /GUARD:CF)
else()
    # GCC/Clang安全选项
    add_compile_options(-Wall -Wextra -Wpedantic -Wno-unused-parameter -Wno-format-truncation)
    if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
        # GCC 专有关断项：clang 无 -Wstringop-overflow，未知 -Wno-* 会被
        # 目标级 -Werror 升级为硬错误（macOS/clang 腿实报）
        add_compile_options(-Wno-stringop-overflow)
    endif()
    if(WARNINGS_AS_ERRORS)
        add_compile_options(-Werror=all -Werror=extra)
        add_compile_options(-Wno-error=format-truncation)
    endif()
    add_compile_options(-fstack-protector-strong -fno-omit-frame-pointer)
    add_compile_definitions(_GNU_SOURCE)
    # IRON-12 路径隐私：日志 __FILE__ 不暴露构建机绝对路径（社区用户可安装任意路径，
    # 日志中的绝对源码路径即信息泄露）。-ffile-prefix-map 将源码前缀映射为相对标识，
    # 映射按最长前缀优先生效，故先映射伞仓根再映射 agentrt 源码树。
    # get_filename_component 规范化前缀，避免 'agentrt/..' 未展开导致前缀失配。
    get_filename_component(_AIRY_HUB_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
    add_compile_options(-ffile-prefix-map=${_AIRY_HUB_ROOT}=agentrt-hub)
    add_compile_options(-ffile-prefix-map=${CMAKE_CURRENT_SOURCE_DIR}=agentrt)
    # _FORTIFY_SOURCE=2 需要 -O1 或更高优化级别，Debug 构建时跳过以避免
    # "_FORTIFY_SOURCE requires compiling with optimization" 警告
    if(NOT "${CMAKE_BUILD_TYPE}" STREQUAL "Debug" AND NOT "${CMAKE_BUILD_TYPE}" STREQUAL "")
        add_compile_definitions(_FORTIFY_SOURCE=2)
    endif()

    if(AIRY_COMPLIANCE_STRICT)
        add_compile_definitions(AIRY_COMPLIANCE_STRICT)
        add_compile_options("-include" "${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/compliance/banned_functions.h")

        # 注意：内存子系统实现层的 AIRY_COMPLIANCE_IMPL 豁免由各子目录的
        # CMakeLists.txt 中的 set_source_files_properties 设置，因为该属性
        # 仅在目标创建的目录作用域内生效。
        # 详见：atoms/corekern/CMakeLists.txt
        #       cupolas/CMakeLists.txt
        #       commons/CMakeLists.txt
    endif()

    # 链接器安全选项
    if(UNIX AND NOT APPLE)
        add_link_options(-Wl,-z,relro -Wl,-z,now)
    elseif(APPLE)
        add_link_options(-Wl,-dead_strip)
    endif()
    if(CMAKE_C_COMPILER_ID STREQUAL "GNU")
        add_link_options(-Wno-stringop-overflow)
    endif()
endif()

# Sanitizer支持（仅GCC/Clang）
# 四重运行时检测：AddressSanitizer + LeakSanitizer + UndefinedBehaviorSanitizer + ThreadSanitizer
if(ENABLE_SANITIZERS AND NOT MSVC)
    if(CMAKE_C_COMPILER_ID MATCHES "GNU|Clang")
        # LSan（leak）仅 Linux 可用：macOS 的 clang 链接期报
        # "unsupported option '-fsanitize=leak'"，Apple 平台排除 LSan
        # 保留 ASan + UBSan（float-divide-by-zero 两个平台均支持）。
        if(APPLE)
            add_compile_options(-fsanitize=address,undefined,float-divide-by-zero -fno-omit-frame-pointer)
            add_link_options(-fsanitize=address,undefined,float-divide-by-zero)
        else()
            add_compile_options(-fsanitize=address,undefined,leak,float-divide-by-zero -fno-omit-frame-pointer)
            add_link_options(-fsanitize=address,undefined,leak,float-divide-by-zero)
        endif()
        # CI环境变量：halt_on_error确保任何检测到的问题立即阻断
        set(ENV{ASAN_OPTIONS} "halt_on_error=1:detect_stack_use_after_return=1:detect_leaks=1")
        if(NOT APPLE)
            if(AIRY_LSAN_SUP)
                set(ENV{LSAN_OPTIONS} "suppressions=${AIRY_LSAN_SUP}")
            else()
                set(ENV{LSAN_OPTIONS} "print_suppressions=0")
            endif()
        endif()
        set(ENV{UBSAN_OPTIONS} "halt_on_error=1:print_stacktrace=1")
        if(APPLE)
            airy_print_ok("Sanitizers enabled: ASan + UBSan (LSan not available on macOS)")
        else()
            airy_print_ok("Sanitizers enabled: ASan + LSan + UBSan")
        endif()
    else()
        airy_print_warn("Sanitizers only supported for GCC/Clang compilers")
    endif()
endif()

# ThreadSanitizer 独立选项（不与 ASan 同时使用）
option(ENABLE_TSAN "Enable ThreadSanitizer (disables other sanitizers)" OFF)
if(ENABLE_TSAN AND NOT MSVC)
    if(CMAKE_C_COMPILER_ID MATCHES "GNU|Clang")
        add_compile_options(-fsanitize=thread -fno-omit-frame-pointer)
        add_link_options(-fsanitize=thread)
        set(ENV{TSAN_OPTIONS} "halt_on_error=1:history_size=7:second_deadlock_stack=1")
        airy_print_ok("ThreadSanitizer enabled")
    endif()
endif()

# MSVC Release模式特殊处理：解决/O2与/RTC1冲突
if(MSVC AND CMAKE_BUILD_TYPE STREQUAL "Release")
    # 移除默认的/RTC1标志（如果存在），因为与/O2不兼容
    string(REPLACE "/RTC1" "" CMAKE_C_FLAGS_RELEASE "${CMAKE_C_FLAGS_RELEASE}")
    string(REPLACE "/RTC1" "" CMAKE_CXX_FLAGS_RELEASE "${CMAKE_CXX_FLAGS_RELEASE}")
    airy_print_info("Adjusted MSVC Release flags to avoid /O2 and /RTC1 conflict")
endif()

# 调试符号（由构建类型控制）
if(CMAKE_BUILD_TYPE STREQUAL "Debug" OR CMAKE_BUILD_TYPE STREQUAL "RelWithDebInfo")
    if(MSVC)
        add_compile_options(/Zi /Ob0 /Od /RTC1)  # 调试信息，禁用优化，运行时检查
        add_link_options(/DEBUG)
    else()
        add_compile_options(-g -O0 -fno-inline)  # 调试信息，无优化，禁用内联
    endif()
elseif(CMAKE_BUILD_TYPE STREQUAL "Release")
    if(MSVC)
        add_compile_options(/O2 /Ob2 /Oi /Ot /GL /Zi)  # 优化选项 + PDB 诊断符号
        add_link_options(/LTCG /DEBUG)  # 链接时代码生成 + 生成 PDB
    else()
        # -ffat-lto-objects: 让 LTO 对象同时包含 GIMPLE 字节码和机器代码。
        # 这样链接器扫描静态库时可用传统符号表解析，避免 LTO 符号摘要导致的
        # undefined reference 错误（LTO + ASan 组合下尤其常见）。
        # 代价：对象文件体积约增加 2x，但保留了 LTO 跨模块优化能力。
        # 注意：Apple clang（macOS）不支持 -ffat-lto-objects
        # （"unsupported option"），故探测后启用；探测失败
        # 回退纯 -O3 无 LTO，不影响正确性。
        include(CheckCCompilerFlag)
        check_c_compiler_flag("-flto -ffat-lto-objects" AIRY_HAVE_FAT_LTO_OBJECTS)
        if(AIRY_HAVE_FAT_LTO_OBJECTS)
            add_compile_options(-O3 -flto -ffat-lto-objects)
            add_link_options(-flto -ffat-lto-objects)
        else()
            add_compile_options(-O3)
        endif()
        add_compile_definitions(NDEBUG)
        # 发行制品体积控制：链接期 strip 符号表与残留 debug 段。
        # Sanitizer 构建保留符号（ASan 符号化依赖），仅纯 Release 剥离。
        # 符号审计类验证目标（如 WS-8 的 agentrt_atoms_standalone）
        # 需保留 .symtab，置目标属性 AIRY_KEEP_SYMBOLS 即豁免。
        if(NOT ENABLE_SANITIZERS)
            add_link_options("$<$<NOT:$<BOOL:$<TARGET_PROPERTY:AIRY_KEEP_SYMBOLS>>>:-s>")
        endif()
    endif()
endif()

# 代码覆盖率支持
if(ENABLE_COVERAGE)
    if(CMAKE_C_COMPILER_ID MATCHES "GNU|Clang")
        add_compile_options(-fprofile-arcs -ftest-coverage)
        add_link_options(-fprofile-arcs -ftest-coverage -lgcov)
        airy_print_ok("Code coverage enabled for ${CMAKE_C_COMPILER_ID}")
    elseif(MSVC)
        airy_print_warn("Code coverage for MSVC requires Visual Studio professional edition")
    else()
        airy_print_warn("Code coverage only supported for GCC/Clang and MSVC compilers")
    endif()
endif()

# 查找必需的系统依赖
# FindThreads 在 Linux/macOS/Windows 均可用：macOS 与 Linux 返回
# pthread 库，Windows 返回空（线程支持内建于 CRT）。全树大量 target
# 引用 Threads::Threads（airy_common/svc_common/cupolas/各 daemon），
# 必须无条件查找，否则 Windows 配置阶段即报
# "link interface contains Threads::Threads but the target was not found"。
find_package(Threads REQUIRED)
if(CMAKE_THREAD_LIBS_INIT)
    airy_print_ok("Threads found: ${CMAKE_THREAD_LIBS_INIT}")
endif()

# ============================================================
# 集中化第三方依赖检测（单一依赖检测点）
# 所有子模块通过 target_link_libraries 获取依赖，
# 禁止在子模块中重复 find_package / pkg_check_modules
# ============================================================
find_package(PkgConfig QUIET)

# --- SQLite3 ---
find_package(SQLite3 QUIET)
if(NOT SQLite3_FOUND AND PkgConfig_FOUND)
    pkg_check_modules(SQLITE3 QUIET sqlite3)
endif()
if(NOT SQLite3_FOUND AND NOT SQLITE3_FOUND)
    find_path(_SQLITE3_INCLUDE_DIR sqlite3.h)
    find_library(_SQLITE3_LIBRARY sqlite3)
    if(_SQLITE3_INCLUDE_DIR AND _SQLITE3_LIBRARY)
        set(SQLite3_INCLUDE_DIRS ${_SQLITE3_INCLUDE_DIR})
        set(SQLite3_LIBRARIES ${_SQLITE3_LIBRARY})
        set(SQLite3_FOUND TRUE)
    endif()
endif()
if(SQLite3_FOUND OR SQLITE3_FOUND)
    set(AIRY_HAS_SQLITE3 TRUE CACHE BOOL "SQLite3 available")
    airy_print_ok("SQLite3 found: ${SQLite3_LIBRARIES}${SQLITE3_LIBRARIES}")
else()
    set(AIRY_HAS_SQLITE3 FALSE CACHE BOOL "SQLite3 available")
    airy_print_warn("SQLite3 not found, registry/vector-store features disabled")
endif()

# --- cJSON ---
find_package(cJSON QUIET)
if(NOT cJSON_FOUND AND PkgConfig_FOUND)
    pkg_check_modules(CJSON QUIET libcjson)
endif()
# 部分发行版（如 Ubuntu 20.04）libcjson-dev 不安装 .pc 文件，
# pkg-config 与 find_package 均失效，回退 find_library 直查。
if(NOT cJSON_FOUND AND NOT CJSON_FOUND)
    find_path(CJSON_INCLUDE_DIR cjson/cJSON.h)
    find_library(CJSON_LIBRARY NAMES cjson)
    if(CJSON_INCLUDE_DIR AND CJSON_LIBRARY)
        set(CJSON_INCLUDE_DIRS ${CJSON_INCLUDE_DIR})
        set(CJSON_LIBRARIES ${CJSON_LIBRARY})
        set(CJSON_FOUND TRUE)
    endif()
endif()
if(cJSON_FOUND OR CJSON_FOUND)
    set(AIRY_HAS_CJSON TRUE CACHE BOOL "cJSON available")
    airy_print_ok("cJSON found: ${cJSON_VERSION}${CJSON_VERSION}")
else()
    message(FATAL_ERROR
        "cJSON not found: agentrt requires cJSON for protocol serialization; "
        "install libcjson-dev/libcjson-devel or provide cJSON via vcpkg/pkg-config")
endif()
# cJSON 头目录统一纳入全 target 可见 include 路径：find_package/pkg 检测
# 各自写入不同前缀变量（cJSON_*/CJSON_*），且安装目录不在系统默认搜索
# 路径（macOS Homebrew /opt/homebrew 等）时，直接 #include <cjson/cJSON.h>
# 的下游 TU（如 atoms/coreloopthree cognition）会 "file not found"。此处
# 等价于系统默认路径的聚合面，Linux（/usr/include/cjson）下为空无副作用。
if(cJSON_INCLUDE_DIRS)
    include_directories(${cJSON_INCLUDE_DIRS})
endif()
if(CJSON_INCLUDE_DIRS)
    include_directories(${CJSON_INCLUDE_DIRS})
endif()

# --- OpenSSL ---
find_package(OpenSSL QUIET)
if(OpenSSL_FOUND)
    set(AIRY_HAS_OPENSSL TRUE CACHE BOOL "OpenSSL available")
    airy_print_ok("OpenSSL found: ${OpenSSL_VERSION}")
else()
    set(AIRY_HAS_OPENSSL FALSE CACHE BOOL "OpenSSL available")
    airy_print_warn("OpenSSL not found, crypto features disabled")
endif()

# --- libcurl ---
find_package(CURL QUIET)
if(NOT CURL_FOUND AND PkgConfig_FOUND)
    pkg_check_modules(LIBCURL QUIET libcurl)
endif()
if(CURL_FOUND OR LIBCURL_FOUND)
    set(AIRY_HAS_CURL TRUE CACHE BOOL "libcurl available")
    airy_print_ok("libcurl found: ${CURL_LIBRARIES}${LIBCURL_LIBRARIES}")
else()
    set(AIRY_HAS_CURL FALSE CACHE BOOL "libcurl available")
    airy_print_warn("libcurl not found, HTTP client features disabled")
endif()

# --- libmicrohttpd ---
find_package(libmicrohttpd QUIET)
if(NOT libmicrohttpd_FOUND AND PkgConfig_FOUND)
    pkg_check_modules(MICROHTTPD QUIET libmicrohttpd)
endif()
# 交叉编译（sysroot 无 gnutls.pc 等传递依赖）时 pkg-config 校验失败，
# 回退 find_library 直查（同 SQLite3 既有模式）。
# Windows (vcpkg libmicrohttpd port)：导入库文件名为 libmicrohttpd.lib
# （非 microhttpd.lib），#112 实证只查 microhttpd 导致 AIRY_HAS_MICROHTTPD
# FALSE、gateway_d 26×LNK2001（MHD_* + http_gateway 内部符号）。两名字
# 都查：POSIX 是 -lmicrohttpd（libmicrohttpd.so 软链 = libmicrohttpd.so）。
if(NOT libmicrohttpd_FOUND AND NOT MICROHTTPD_FOUND)
    find_path(_MICROHTTPD_INCLUDE_DIR microhttpd.h)
    find_library(_MICROHTTPD_LIBRARY NAMES microhttpd libmicrohttpd)
    # vcpkg classic 安装树兜底：libmicrohttpd 各版本 port 在 Windows 的
    # 落盘名不一（microhttpd.lib / libmicrohttpd.lib，随构建方式变），且
    # 头/库可能只经 MSBuild 全局 include/lib 注入、find_path/find_library
    # 均落空（run 34047535635 实证 libmicrohttpd 1.0.5 已安装仍未命中）。
    # 直接以 vcpkg 安装树显式 HINTS/glob 双查（含 include 显式补查）。
    if(WIN32 AND (NOT _MICROHTTPD_INCLUDE_DIR OR NOT _MICROHTTPD_LIBRARY))
        if(DEFINED VCPKG_INSTALLED_DIR AND DEFINED VCPKG_TARGET_TRIPLET)
            set(_MHD_BASE "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}")
        else()
            set(_MHD_BASE "$ENV{VCPKG_INSTALLATION_ROOT}/installed/x64-windows")
        endif()
        if(NOT _MICROHTTPD_INCLUDE_DIR)
            find_path(_MICROHTTPD_INCLUDE_DIR microhttpd.h
                HINTS "${_MHD_BASE}/include" NO_DEFAULT_PATH)
        endif()
        if(NOT _MICROHTTPD_LIBRARY)
            file(GLOB _MHD_GLOB "${_MHD_BASE}/lib/*microhttpd*.lib")
            list(LENGTH _MHD_GLOB _MHD_GLOB_N)
            if(_MHD_GLOB_N EQUAL 1)
                set(_MICROHTTPD_LIBRARY ${_MHD_GLOB})
            elseif(NOT _MHD_GLOB_N EQUAL 0)
                list(GET _MHD_GLOB 0 _MICROHTTPD_LIBRARY)
            endif()
        endif()
        if(NOT _MICROHTTPD_LIBRARY OR NOT _MICROHTTPD_INCLUDE_DIR)
            message(WARNING "[libmicrohttpd] vcpkg base=${_MHD_BASE} include='${_MICROHTTPD_INCLUDE_DIR}' lib='${_MICROHTTPD_LIBRARY}' glob='${_MHD_GLOB}'")
        endif()
    endif()
    if(_MICROHTTPD_INCLUDE_DIR AND _MICROHTTPD_LIBRARY)
        set(MICROHTTPD_INCLUDE_DIRS ${_MICROHTTPD_INCLUDE_DIR})
        set(MICROHTTPD_LIBRARIES ${_MICROHTTPD_LIBRARY})
        set(MICROHTTPD_FOUND TRUE)
    endif()
endif()
# pkg-config 的 MICROHTTPD_LIBRARIES 只有库名（-lmicrohttpd），不含 -L；
# 非系统前缀（如 /usr/local）时链接器默认不搜索该目录，gateway_d 最终链接
# 会报 undefined reference MHD_*。改用绝对路径的 LINK_LIBRARIES 下发，
# 各子目录沿用同一变量即可，无需逐处补 -L。
if(MICROHTTPD_FOUND AND MICROHTTPD_LINK_LIBRARIES)
    set(MICROHTTPD_LIBRARIES ${MICROHTTPD_LINK_LIBRARIES})
endif()
if(libmicrohttpd_FOUND OR MICROHTTPD_FOUND)
    set(AIRY_HAS_MICROHTTPD TRUE CACHE BOOL "libmicrohttpd available")
    airy_print_ok("libmicrohttpd found")
else()
    set(AIRY_HAS_MICROHTTPD FALSE CACHE BOOL "libmicrohttpd available")
    airy_print_warn("libmicrohttpd not found, HTTP gateway may be limited")
endif()

# --- libwebsockets ---
find_package(libwebsockets QUIET)
if(NOT libwebsockets_FOUND AND PkgConfig_FOUND)
    pkg_check_modules(LIBWEBSOCKETS QUIET libwebsockets)
endif()
# 交叉编译：libwebsockets.pc 的 Requires.private（libcap 等）缺失时
# pkg-config 校验失败，回退 find_library 直查。
if(NOT libwebsockets_FOUND AND NOT LIBWEBSOCKETS_FOUND)
    find_path(_LWS_INCLUDE_DIR libwebsockets.h)
    find_library(_LWS_LIBRARY websockets)
    if(_LWS_INCLUDE_DIR AND _LWS_LIBRARY)
        set(LIBWEBSOCKETS_INCLUDE_DIRS ${_LWS_INCLUDE_DIR})
        set(LIBWEBSOCKETS_LIBRARIES ${_LWS_LIBRARY})
        set(LIBWEBSOCKETS_FOUND TRUE)
    endif()
endif()
if(libwebsockets_FOUND OR LIBWEBSOCKETS_FOUND)
    set(AIRY_HAS_LIBWEBSOCKETS TRUE CACHE BOOL "libwebsockets available")
    airy_print_ok("libwebsockets found")
else()
    set(AIRY_HAS_LIBWEBSOCKETS FALSE CACHE BOOL "libwebsockets available")
    airy_print_warn("libwebsockets not found, WebSocket features disabled")
endif()

# --- libevent ---
find_package(libevent CONFIG QUIET)
if(NOT libevent_FOUND AND PkgConfig_FOUND)
    pkg_check_modules(LIBEVENT QUIET libevent)
endif()
if(libevent_FOUND OR LIBEVENT_FOUND)
    set(AIRY_HAS_LIBEVENT TRUE CACHE BOOL "libevent available")
    airy_print_ok("libevent found")
else()
    set(AIRY_HAS_LIBEVENT FALSE CACHE BOOL "libevent available")
    airy_print_warn("libevent not found, event-loop features disabled")
endif()

# --- nghttp2（HTTP/2）---
# 前置探测：daemons/（gateway_d）在 gateway/ 之前 add_subdirectory，
# 若在子模块探测则首次 configure 时 AIRY_HAS_HTTP2 恒为 FALSE，HTTP/2
# 首次构建被静默禁用、二次 configure 才生效。根级先行探测保证首次即正确
# （gateway/ 子模块保留同逻辑，CACHE 已设时幂等）。
#
# WIN32 在本权威写入点强制关闭：http2 家族实现是 POSIX-only
# （pthread 事件循环 + fcntl F_GETFL/O_NONBLOCK + poll/nfds_t），
# gateway_lib_obj 未接 winpthreads，MSVC 编译必报 C2065。子模块侧
# 后续无 FORCE 的 CACHE 写覆盖不了此处已定的值，故门控必须落在根级。
# Windows 原生线程模型移植完成后再恢复（fc527de 同裁决）。
if(WIN32)
    set(AIRY_HAS_HTTP2 FALSE CACHE BOOL "nghttp2 available" FORCE)
    airy_print_warn("HTTP/2 gateway disabled on Windows (POSIX-only implementation)")
else()
    find_library(_NGHTTP2_LIBRARY NAMES nghttp2)
    if(NOT _NGHTTP2_LIBRARY)
        find_file(_NGHTTP2_LIBRARY
            NAMES libnghttp2.so.14 libnghttp2.so.19 libnghttp2.so
            PATHS /usr/lib/x86_64-linux-gnu /usr/lib /usr/local/lib
        )
    endif()
    if(_NGHTTP2_LIBRARY)
        set(AIRY_HAS_HTTP2 TRUE CACHE BOOL "nghttp2 available")
        airy_print_ok("nghttp2 found: ${_NGHTTP2_LIBRARY} (HTTP/2 gateway enabled)")
    else()
        set(AIRY_HAS_HTTP2 FALSE CACHE BOOL "nghttp2 available")
        airy_print_warn("nghttp2 not found, HTTP/2 gateway disabled")
    endif()
endif()

# --- GTest ---
if(BUILD_TESTS)
    find_package(GTest QUIET)
    if(GTest_FOUND)
        set(AIRY_HAS_GTEST TRUE CACHE BOOL "GTest available")
        airy_print_ok("GTest found: ${GTEST_LIBRARIES}")
    else()
        set(AIRY_HAS_GTEST FALSE CACHE BOOL "GTest available")
        airy_print_warn("GTest not found, tests will use custom framework")
    endif()
endif()

# --- CMocka ---
if(BUILD_TESTS)
    find_package(cmocka QUIET)
    if(NOT cmocka_FOUND)
        find_package(Cmocka QUIET)
    endif()
    if(cmocka_FOUND OR CMOCKA_FOUND)
        set(AIRY_HAS_CMOCKA TRUE CACHE BOOL "cmocka available")
        if(NOT CMOCKA_LIBRARIES)
            set(CMOCKA_LIBRARIES ${cmocka_LIBRARIES} CACHE STRING "cmocka libraries" FORCE)
        endif()
        if(NOT CMOCKA_INCLUDE_DIRS)
            set(CMOCKA_INCLUDE_DIRS ${cmocka_INCLUDE_DIRS} CACHE STRING "cmocka include dirs" FORCE)
        endif()
        airy_print_ok("cmocka found")
    else()
        set(AIRY_HAS_CMOCKA FALSE CACHE BOOL "cmocka available")
        airy_print_warn("cmocka not found, some tests may use stub framework")
    endif()
endif()

# 创建 INTERFACE 库用于传递全局依赖编译定义
add_library(airy_compile_defs INTERFACE)
if(AIRY_HAS_SQLITE3)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_SQLITE3)
endif()
if(AIRY_HAS_CJSON)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_CJSON)
endif()
if(AIRY_HAS_OPENSSL)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_OPENSSL)
endif()
if(AIRY_HAS_CURL)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_CURL)
endif()
if(AIRY_HAS_MICROHTTPD)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_MICROHTTPD)
endif()
if(AIRY_HAS_LIBWEBSOCKETS)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_LIBWEBSOCKETS)
endif()
if(AIRY_HAS_LIBEVENT)
    target_compile_definitions(airy_compile_defs INTERFACE AIRY_HAS_LIBEVENT)
endif()
# 检测到的依赖标志同时全局下发（add_compile_definitions），保证未链接
# airy_compile_defs 的目标与依赖检测结果视图一致。
# 检测点仍单一（上方 find_*），cJSON 缺失在配置期硬失败。
if(AIRY_HAS_SQLITE3)
    add_compile_definitions(AIRY_HAS_SQLITE3)
endif()
if(AIRY_HAS_CJSON)
    add_compile_definitions(AIRY_HAS_CJSON)
endif()
if(AIRY_HAS_OPENSSL)
    add_compile_definitions(AIRY_HAS_OPENSSL)
endif()
if(AIRY_HAS_CURL)
    add_compile_definitions(AIRY_HAS_CURL)
endif()
if(AIRY_HAS_MICROHTTPD)
    add_compile_definitions(AIRY_HAS_MICROHTTPD)
endif()
if(AIRY_HAS_LIBWEBSOCKETS)
    add_compile_definitions(AIRY_HAS_LIBWEBSOCKETS)
endif()
if(AIRY_HAS_LIBEVENT)
    add_compile_definitions(AIRY_HAS_LIBEVENT)
endif()

# ============================================================
# 跨平台系统库统一管理（禁止硬编码平台库）
# airy_platform_libs, dl, pthread, m, ws2_32 等通过此 INTERFACE 库统一提供
# 平台映射：
#   - m（libm）：POSIX 平台存在；MSVC 无独立 m.lib（数学函数在 CRT 内），
#     直接链接裸 `m` 会报 LNK1104，故仅非 MSVC 提供。
#   - dl：仅 Linux（macOS libSystem 内建，Windows 无）。
#   - ws2_32：仅 Windows。
# ============================================================
add_library(airy_platform_libs INTERFACE)
if(UNIX AND NOT APPLE)
    target_link_libraries(airy_platform_libs INTERFACE dl)
    # shm_open/shm_unlink：glibc<2.34 位于 librt，需显式链接；
    # glibc>=2.34 已并入 libc（librt 存在但为空，链接无副作用）。
    find_library(RT_LIBRARY NAMES rt)
    if(RT_LIBRARY)
        target_link_libraries(airy_platform_libs INTERFACE ${RT_LIBRARY})
    endif()
endif()
if(NOT MSVC)
    # macOS 的 libSystem 已内建 dl/uuid/m，无需独立库；此分支同时覆盖 Linux 的 m
    target_link_libraries(airy_platform_libs INTERFACE m)
endif()
if(WIN32)
    target_link_libraries(airy_platform_libs INTERFACE ws2_32)
endif()

# ============================================================
# 64 位原子操作架构兼容
# C11 _Atomic int64_t/uint64_t/double 在部分 32 位目标上无法编译为
# 原生指令：riscv32（RV32A 无 64 位原子指令）、armv6 等会生成对
# libatomic 的 libcall（__atomic_load_8/__atomic_store_8/__atomic_*_8）。
# i686（cmpxchg8b）与 armv7l（ldrexd/strexd）通常原生 lock-free。
# 通过编译链接探测决定是否需要显式链接 libatomic，避免 riscv32 等
# 架构链接期 undefined reference。探测代码故意做一次 64 位原子
# 读写+CAS：若无原生支持，链接阶段将因 libatomic libcall 失败。
# ============================================================
include(CheckCSourceCompiles)
# libatomic 是 GCC/Clang 生态概念。MSVC 无 _Atomic（C11 原子走 Interlocked
# 原生实现），探测代码会编译失败而被误判为"需链接 libatomic"，进而产生
# LNK1181 cannot open input file 'atomic.lib'（build-test #109 实证）。
if(CMAKE_C_COMPILER_ID MATCHES "GNU|Clang")
    check_c_source_compiles("
    #include <stdatomic.h>
    _Atomic long long g_atomic64;
    int main(void) {
        long long v = 0;
        atomic_store_explicit(&g_atomic64, 42LL, memory_order_relaxed);
        (void)atomic_load_explicit(&g_atomic64, memory_order_relaxed);
        (void)atomic_compare_exchange_strong_explicit(&g_atomic64, &v, 1LL,
                                                      memory_order_relaxed, memory_order_relaxed);
        return 0;
    }
    " AIRY_HAVE_NATIVE_ATOMIC64)
    if(NOT AIRY_HAVE_NATIVE_ATOMIC64)
        message(STATUS "64-bit atomics not native on this target; linking libatomic")
        target_link_libraries(airy_platform_libs INTERFACE atomic)
    endif()
endif()

# ============================================================
# 测试链接选项统一管理（禁止硬编码链接器标志）
# --allow-multiple-definition 仅在 Linux/GNU ld 下有效
# ============================================================
add_library(airy_test_ldflags INTERFACE)
if(UNIX AND NOT APPLE)
    target_link_options(airy_test_ldflags INTERFACE -Wl,--allow-multiple-definition)
endif()

# 包含子目录
if(AIRY_BUILD_ALL)
    airy_print_section("Building AgentRT core components")

    # 全局include路径（确保所有模块都能找到commons的头文件）
    # P0.17 IRON-6 跨层耦合禁令修复:
    # commons 权威路径必须声明在 daemons/common/include 之前。
    # include_directories() 是全局命令，影响所有目标，路径顺序决定 -I 查找顺序。
    # 若 daemons/common/include 在前，atoms 源代码 #include 的 daemon 框架重导出头
    # 会先命中 daemons 侧同名头（虽然内部经相对路径到达 commons，但仍构成
    # 编译期 atoms→daemons 反向依赖）。将 daemons/common/include 移至 commons 路径之后，
    # 确保 atoms 直接解析 commons 权威版本。
    # 0.1.19 g12e 全局面收敛：daemons/common/include 与 gateway/src 已退出全局面。
    # daemons 各目标经 svc_common PUBLIC 接口继承前者；gateway 库目标 PUBLIC 挂载
    # src/ 自供，唯一跨域消费者 daemons/gateway_d 亦自带目录级注入。全局面仅保留
    # commons 权威路径，同名重导出兼容头对所有模块永不命中。
    include_directories(
        ${CMAKE_CURRENT_SOURCE_DIR}/commons
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/include
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/compat
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/memory
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/string
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/logging
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/error
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/platform/include
        # P0.17 阶段 3/4: svc_common.h / daemon_rpc_client.h 等经 commons/utils/ipc
        # （IPC Bus 族 ipc_service_bus.h / daemon_bootstrap_ipc.h / ipc_bus_helper.h
        #  已随 0.1.19 t213 退役删除）
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/ipc
        # P0.17 阶段 4: daemon_bootstrap_sd.h、service_discovery.h、service_discovery_helper.h 迁移至 commons/utils/sd
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/sd
        # WS8-04: 跨层边界契约类型（SSoT）位于 commons/utils/types
        # （safety_guard_types.h / llm_service_types.h / tool_service_types.h /
        #  tool_approval_types.h），atoms 与 daemons 两侧均经此路径解析。
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/types
        # P0.17 阶段 5: thread_pool.h 迁移至 commons/utils/sync
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/utils/sync
        # P0.17 阶段 1: airy_defaults.h 位于 commons/include
        ${CMAKE_CURRENT_SOURCE_DIR}/commons/include
        # corekern include 不进入全局面——可见面收缩为「atoms 内部
        # （airy_core/coreloopthree PRIVATE）+ daemons 服务面（daemons/
        # 目录级注入）」。gateway/CLI/cupolas 等客户端面不再看见内核头。
        ${CMAKE_CURRENT_SOURCE_DIR}/protocols/include
    )

    # 闭源 atoms 预编译模式：头文件树镜像源码相对结构（atoms/<...>/include 等）。
    # 追加在全局 include 末尾（不做 BEFORE）：commons 等公开源码路径优先，
    # 避免 atoms 与 commons 同名头（如 export.h）被遮蔽；atoms 公共头由
    # prebuilt 路径补缺。源码路径缺失时编译器自动忽略对应 -I，
    # 因此该注入对源码构建零影响（仅当 AIRY_ATOMS_PREBUILT_DIR 设置时生效）。
    if(AIRY_ATOMS_PREBUILT_DIR)
        airy_print_ok("Atoms prebuilt include dirs: ${AIRY_ATOMS_PREBUILT_DIR}")
        include_directories(
            # corekern 头不全局注入（含预编译镜像），改由
            # AIRY_COREKERN_INCLUDE_DIR 供 atoms 内部与 daemons 服务面按需获取。
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/coreloopthree/include
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/coreloopthree/src/cognition
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/coreloopthree/src/cognition/grad
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/coreloopthree/src/cognition/foundation
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/memory/include
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/taskflow/include
            ${AIRY_ATOMS_PREBUILT_DIR}/atoms/syscall/include
        )
    endif()

    # 验证全局 include 路径是否存在
    airy_print_info("Verifying global include directories...")
    set(_global_inc_dirs
        commons
        commons/utils/include
        commons/utils/compat
        commons/utils/memory
        commons/utils/string
        commons/utils/logging
        commons/utils/error
        commons/platform/include
        commons/utils/ipc
        commons/utils/sd
        commons/utils/types
        commons/utils/sync
        commons/include
        protocols/include
    )
    foreach(_inc ${_global_inc_dirs})
        if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${_inc}")
            airy_print_ok("  ${_inc}")
        else()
            airy_print_error("  ${_inc} — MISSING!")
        endif()
    endforeach()

    # 依赖检测汇总
    airy_print_section("Dependency Detection Summary")
    foreach(_dep_info
            "SQLite3:       ${AIRY_HAS_SQLITE3}"
            "cJSON:         ${AIRY_HAS_CJSON}"
            "OpenSSL:       ${AIRY_HAS_OPENSSL}"
            "libcurl:       ${AIRY_HAS_CURL}"
            "libmicrohttpd: ${AIRY_HAS_MICROHTTPD}"
            "libwebsockets: ${AIRY_HAS_LIBWEBSOCKETS}"
            "libevent:      ${AIRY_HAS_LIBEVENT}")
        if(_dep_info MATCHES ": +(ON|YES|TRUE|1)")
            airy_print_ok("  ${_dep_info}")
        else()
            airy_print_warn("  ${_dep_info}")
        endif()
    endforeach()

    # 主要AgentRT组件（原 agentrt/agentrt/CMakeLists.txt，取消嵌套后合并至此）
    airy_print_info("Configuring AgentRT core components...")

    # 从根 CMakeLists.txt 传播依赖可用性标志
    if(AIRY_HAS_CJSON)
        set(AIRY_HAS_CJSON TRUE CACHE BOOL "cJSON available for agentrt")
    endif()
    if(AIRY_HAS_CURL)
        set(AIRY_HAS_CURL TRUE CACHE BOOL "CURL available for agentrt")
    endif()
    if(AIRY_HAS_OPENSSL)
        set(AIRY_HAS_OPENSSL TRUE CACHE BOOL "OpenSSL available for agentrt")
    endif()
    if(AIRY_HAS_MICROHTTPD)
        set(AIRY_HAS_MICROHTTPD TRUE CACHE BOOL "libmicrohttpd available for agentrt")
    endif()
    if(AIRY_HAS_LIBWEBSOCKETS)
        set(AIRY_HAS_LIBWEBSOCKETS TRUE CACHE BOOL "libwebsockets available for agentrt")
    endif()

    # ============================================================
    # 模块选项设置（含平台支持矩阵默认值）
    # 默认值按平台能力对齐；显式 -DBUILD_*=... 传参仍可覆盖，为
    # Windows 移植预留显式 opt-in 开发路径（不 FORCE、不吞用户意图）。
    # ============================================================
    option(BUILD_ATOMS "Build atoms module (core kernel components)" ON)
    option(BUILD_COMMONS "Build commons module (common utilities)" ON)
    option(BUILD_CUPOLAS "Build cupolas module (security framework)" ON)
    option(BUILD_LANGUAGE_POLICY "Build language-policy module (inference language policy)" ON)
    option(BUILD_COGNITION_STRATEGY "Build cognition dispatch strategy product library" ON)
    # canary 自演进门控（r13 §7.0.2）：C11 + libc 零 agentrt 依赖，
    # 三平台默认可构建，无平台支持矩阵门控。
    option(BUILD_CANARY "Build canary evolution gate product module" ON)
    # Windows 支持矩阵：daemons 子系统（svc/ipc/
    # discovery/各 *_d 服务）现为 POSIX 绑定——DIR/strings.h/sys/socket/
    # unistd 直引（MSVC 下 C1083/C2065 大面积失败），Windows 侧默认
    # 不构建；全量 Windows 移植待后续三平台打包里程碑落地。
    # CLI（airy_cli）依赖 daemon 控制平面（svc_common/gateway RPC），
    # daemons 缺席时一并退出默认矩阵。
    if(WIN32)
        set(AIRY_DAEMON_DEFAULT OFF)
        set(AIRY_CLI_DEFAULT OFF)
        airy_print_warn("Support matrix: daemons/CLI excluded on Windows (POSIX-bound)")
    else()
        set(AIRY_DAEMON_DEFAULT ON)
        set(AIRY_CLI_DEFAULT ON)
    endif()
    option(BUILD_DAEMON "Build daemon modules (system services)" ${AIRY_DAEMON_DEFAULT})
    option(BUILD_GATEWAY "Build gateway module (API gateway)" ON)
    option(BUILD_HEAPSTORE "Build heapstore module (persistent storage)" ON)
    option(BUILD_CLI "Build interactive CLI product (GCCP + WorkHall)" ${AIRY_CLI_DEFAULT})
    option(BUILD_TOOLKIT "Build toolkit modules (language SDKs)" OFF)

    # 子模块启用状态汇总
    airy_print_info("[MODULE] Submodule build status:")
    airy_print_info("[MODULE]   atoms:    ${BUILD_ATOMS}")
    airy_print_info("[MODULE]   commons:  ${BUILD_COMMONS}")
    airy_print_info("[MODULE]   cupolas:  ${BUILD_CUPOLAS}")
    airy_print_info("[MODULE]   language_policy:  ${BUILD_LANGUAGE_POLICY}")
    airy_print_info("[MODULE]   cog_strat:${BUILD_COGNITION_STRATEGY}")
    airy_print_info("[MODULE]   canary:   ${BUILD_CANARY}")
    airy_print_info("[MODULE]   daemon:   ${BUILD_DAEMON}")
    airy_print_info("[MODULE]   gateway:  ${BUILD_GATEWAY}")
    airy_print_info("[MODULE]   heapstore: ${BUILD_HEAPSTORE}")
    airy_print_info("[MODULE]   toolkit:  ${BUILD_TOOLKIT}")
    airy_print_info("[MODULE]   With MemoryRovol: ${AIRY_WITH_MEMORYROVOL}")

    # 全局特性测试宏定义 - 必须在所有其他配置之前
    if(UNIX AND NOT APPLE)
        add_compile_definitions(
            _POSIX_C_SOURCE=200809L
            _XOPEN_SOURCE=700
            _GNU_SOURCE
        )
        airy_print_ok("POSIX feature test macros enabled for Linux")
    elseif(APPLE)
        add_compile_definitions(
            _POSIX_C_SOURCE=200112L
            _DARWIN_C_SOURCE
        )
        airy_print_ok("POSIX feature test macros enabled for macOS")
    endif()

    if(MSVC)
        if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/cmake/windows_preinclude.h")
            airy_print_ok("[MSVC] Force-include file found: cmake/windows_preinclude.h")
        else()
            airy_print_warn("[MSVC] Force-include file NOT FOUND: cmake/windows_preinclude.h")
        endif()
        add_compile_options(/FI"${CMAKE_CURRENT_SOURCE_DIR}/cmake/windows_preinclude.h")
    endif()

    # 包含子目录（构建顺序：commons 优先于 atoms）
    # corekern 头的权威路径变量——供 atoms
    # 内部目标（airy_core/coreloopthree，PRIVATE）与 daemons 服务面
    # （daemons/ 目录级注入）按需获取；客户端面（gateway/CLI/cupolas）
    # 不再获得该路径。
    if(AIRY_ATOMS_PREBUILT_DIR)
        set(AIRY_COREKERN_INCLUDE_DIR "${AIRY_ATOMS_PREBUILT_DIR}/atoms/corekern/include")
    else()
        set(AIRY_COREKERN_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/atoms/corekern/include")
    endif()

    # products 装配仓落点候选（唯一事实源，全部产品件探测共用）：
    #   1) 伞仓本地布局   <agentrt>/../products
    #   2) CI 取料落点   <agentrt>/agent-workload/products（init-submodules.sh
    #                    与 lf-gate-fixture 均把跨仓料物化到 checkout 根的
    #                    agent-workload/ 之下）
    #   3) workspace 平铺 <agentrt>/../../products
    set(AIRY_PRODUCTS_CANDS
        "${CMAKE_CURRENT_SOURCE_DIR}/../products"
        "${CMAKE_CURRENT_SOURCE_DIR}/agent-workload/products"
        "${CMAKE_CURRENT_SOURCE_DIR}/../../products")

    # cupolas 源目录探测（叶子仓挂点已迁出核心树至 products 装配仓）。
    # CUPOLAS_SRC_DIR 必须先于 add_subdirectory(atoms) 就绪：taskflow/
    # coreloopthree 在配置期引用 cupolas 源码路径；随后 add_subdirectory
    # 以 ${CMAKE_BINARY_DIR}/cupolas 为 binary dir 直挂，维持 arc03 断言
    # 契约（atoms/standalone check_no_daemons.cmake -DCUPOLAS_DIR=）。
    # 优先级：显式 -D 变量 → CUPOLAS_ROOT 环境 → AIRY_PRODUCTS_CANDS。
    if(NOT CUPOLAS_SRC_DIR AND DEFINED ENV{CUPOLAS_ROOT})
        set(CUPOLAS_SRC_DIR "$ENV{CUPOLAS_ROOT}")
    endif()
    if(NOT CUPOLAS_SRC_DIR)
        foreach(_prod IN LISTS AIRY_PRODUCTS_CANDS)
            if(EXISTS "${_prod}/cupolas/CMakeLists.txt")
                set(CUPOLAS_SRC_DIR "${_prod}/cupolas")
                break()
            endif()
        endforeach()
    endif()

    # language-policy 源目录探测（M5-2 策略载荷迁出，台账 §256；与 cupolas
    # 同构：显式 -D 变量 → LANGUAGE_POLICY_ROOT 环境 → AIRY_PRODUCTS_CANDS）。
    # LANGUAGE_POLICY_SRC_DIR 必须先于 add_subdirectory(atoms) 就绪：coreloopthree
    # 桥接块在配置期以变量门探测（TARGET 门在本目录时序恒假，见
    # coreloopthree 桥接注释）。LANGUAGE_POLICY_CONTRACT_DIR 为产品库消费机制核
    # 契约头的锚点，随 AIRY_ATOMS_PREBUILT_DIR 双态（同 AIRY_COREKERN_INCLUDE_DIR）。
    if(NOT LANGUAGE_POLICY_SRC_DIR AND DEFINED ENV{LANGUAGE_POLICY_ROOT})
        set(LANGUAGE_POLICY_SRC_DIR "$ENV{LANGUAGE_POLICY_ROOT}")
    endif()
    if(NOT LANGUAGE_POLICY_SRC_DIR)
        foreach(_prod IN LISTS AIRY_PRODUCTS_CANDS)
            if(EXISTS "${_prod}/language-policy/CMakeLists.txt")
                set(LANGUAGE_POLICY_SRC_DIR "${_prod}/language-policy")
                break()
            endif()
        endforeach()
    endif()
    if(AIRY_ATOMS_PREBUILT_DIR)
        set(LANGUAGE_POLICY_CONTRACT_DIR "${AIRY_ATOMS_PREBUILT_DIR}/atoms/coreloopthree/include")
    else()
        set(LANGUAGE_POLICY_CONTRACT_DIR "${CMAKE_CURRENT_SOURCE_DIR}/atoms/coreloopthree/include")
    endif()

    # cognition 分发策略产品库源目录探测（M5-4 策略载荷迁出，台账 §261；
    # 与 language-policy 同构：显式 -D 变量 → COG_ROOT 环境 →
    # AIRY_PRODUCTS_CANDS）。COG_CONTRACT_DIR 为产品库消费机制核契约头
    # 的锚点，随 AIRY_ATOMS_PREBUILT_DIR 双态。
    if(NOT COG_SRC_DIR AND DEFINED ENV{COG_ROOT})
        set(COG_SRC_DIR "$ENV{COG_ROOT}")
    endif()
    if(NOT COG_SRC_DIR)
        foreach(_prod IN LISTS AIRY_PRODUCTS_CANDS)
            if(EXISTS "${_prod}/cognition/CMakeLists.txt")
                set(COG_SRC_DIR "${_prod}/cognition")
                break()
            endif()
        endforeach()
    endif()
    if(AIRY_ATOMS_PREBUILT_DIR)
        set(COG_CONTRACT_DIR "${AIRY_ATOMS_PREBUILT_DIR}/atoms/coreloopthree/include")
    else()
        set(COG_CONTRACT_DIR "${CMAKE_CURRENT_SOURCE_DIR}/atoms/coreloopthree/include")
    endif()

    # gateway_d 派发面源目录探测（0.1.19 刀H：gateway/src/biz 迁出）。
    # 派发处理器依赖 daemon 公共层与 gateway_d 协议适配头，归属产品/daemon
    # 面而非 gateway 机制核，故寄宿 products/gateway-dispatch。优先级：显式
    # -D 变量 → GATEWAY_DISPATCH_ROOT 环境 → AIRY_PRODUCTS_CANDS。缺席时
    # gateway_d 整体不装配（不产生桩实现）。
    if(NOT GATEWAY_DISPATCH_SRC_DIR AND DEFINED ENV{GATEWAY_DISPATCH_ROOT})
        set(GATEWAY_DISPATCH_SRC_DIR "$ENV{GATEWAY_DISPATCH_ROOT}")
    endif()
    if(NOT GATEWAY_DISPATCH_SRC_DIR)
        foreach(_prod IN LISTS AIRY_PRODUCTS_CANDS)
            if(EXISTS "${_prod}/gateway-dispatch/CMakeLists.txt")
                set(GATEWAY_DISPATCH_SRC_DIR "${_prod}/gateway-dispatch")
                break()
            endif()
        endforeach()
    endif()

    # canary 自演进门控源目录探测（0.1.20，r13 §7.0.2；与 cupolas 同构：
    # 显式 -D 变量 → CANARY_ROOT 环境 → AIRY_PRODUCTS_CANDS）。模块零
    # agentrt 依赖，无装配时序约束；缺席仅告警不装配（不产生桩实现）。
    if(NOT CANARY_SRC_DIR AND DEFINED ENV{CANARY_ROOT})
        set(CANARY_SRC_DIR "$ENV{CANARY_ROOT}")
    endif()
    if(NOT CANARY_SRC_DIR)
        foreach(_prod IN LISTS AIRY_PRODUCTS_CANDS)
            if(EXISTS "${_prod}/canary/CMakeLists.txt")
                set(CANARY_SRC_DIR "${_prod}/canary")
                break()
            endif()
        endforeach()
    endif()

    if(BUILD_COMMONS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/commons/CMakeLists.txt")
        add_subdirectory(commons)
    else()
        airy_print_warn("commons module not found or disabled")
    endif()

    if(BUILD_ATOMS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/atoms/CMakeLists.txt")
        add_subdirectory(atoms)
    else()
        airy_print_warn("atoms module not found or disabled")
    endif()

    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/protocols/CMakeLists.txt")
        add_subdirectory(protocols)
    else()
        airy_print_warn("protocols module not found (leaf submodule worktree empty?)")
    endif()

    if(BUILD_CUPOLAS AND CUPOLAS_SRC_DIR AND EXISTS "${CUPOLAS_SRC_DIR}/CMakeLists.txt")
        add_subdirectory("${CUPOLAS_SRC_DIR}" cupolas)
    else()
        airy_print_warn("cupolas module not mounted (products/cupolas or -DCUPOLAS_SRC_DIR)")
    endif()

    # language-policy 产品库挂载（M5-2，台账 §256）：须在 atoms 之后
    # （airy_common/airy_ipc_ops 目标就绪——产品库 PUBLIC 链接二者）、
    # daemons 之前（think_d 经链接核传递获得产品库与头传播）。
    if(BUILD_LANGUAGE_POLICY AND LANGUAGE_POLICY_SRC_DIR AND EXISTS "${LANGUAGE_POLICY_SRC_DIR}/CMakeLists.txt")
        add_subdirectory("${LANGUAGE_POLICY_SRC_DIR}" language-policy)
    else()
        airy_print_warn("language-policy module not mounted (products/language-policy or -DLANGUAGE_POLICY_SRC_DIR)")
    endif()

    # cognition 分发策略产品库挂载（M5-4，台账 §261）：须在 atoms 之后
    # （airy_common 目标与机制核契约头就绪）、daemons 之前。策略载荷可拔插：
    # 缺席仅告警，机制核 airy_cognition 不依赖本库（注入缝在 cognition.h）。
    if(BUILD_COGNITION_STRATEGY AND COG_SRC_DIR AND EXISTS "${COG_SRC_DIR}/CMakeLists.txt")
        add_subdirectory("${COG_SRC_DIR}" cognition)
    else()
        airy_print_warn("cognition module not mounted (products/cognition or -DCOG_SRC_DIR)")
    endif()

    # canary 自演进门控产品模块挂载（0.1.20，r13 §7.0.2）：零 agentrt
    # 依赖故无时序约束，置于 cognition 之后 daemons 之前维持产品件
    # 装配段一致性。缺席仅告警。
    if(BUILD_CANARY AND CANARY_SRC_DIR AND EXISTS "${CANARY_SRC_DIR}/CMakeLists.txt")
        add_subdirectory("${CANARY_SRC_DIR}" canary)
    else()
        airy_print_warn("canary module not mounted (products/canary or -DCANARY_SRC_DIR)")
    endif()

    # daemons 无条件依赖策略单元：13 个 daemon 的 main.c 与引导面直引
    # "daemon_security_dome.h"、并链接 airy_security_dome（后者由下方
    # products/cupolas/daemon 装配区生成）。cupolas 缺席时该头不存在，
    # 编译会在半程以 file-not-found 停线（285H 实测 51% 处 notify_d /
    # channel_d / maths_d 同因），与「模块缺席仅告警」的告警语义矛盾。
    # 故配置期 fail-closed：缺席即中止，不留半程失败。
    if(BUILD_DAEMON AND NOT (BUILD_CUPOLAS AND CUPOLAS_SRC_DIR))
        message(FATAL_ERROR
            "BUILD_DAEMON=ON requires the cupolas product: daemons include "
            "\"daemon_security_dome.h\" and link airy_security_dome "
            "unconditionally. Provide products/cupolas (or -DCUPOLAS_SRC_DIR=...), "
            "or configure with -DBUILD_DAEMON=OFF.")
    endif()

    if(BUILD_DAEMON AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/daemons/CMakeLists.txt")
        add_subdirectory(daemons)
    else()
        airy_print_warn("daemons module not found or disabled")
    endif()

    # 0.1.19 §254b/§255：cupolas_d 策略壳（含 airy_security_dome 策略单元）
    # 构建位上移至顶层装配区——源随产品壳落 products/cupolas/daemon/
    # （CUPOLAS_SRC_DIR 前段已三态探测），本块注入机制核锚点
    # AGENTRT_DAEMONS_ROOT / AGENTRT_COMMONS_ROOT 供其消费。须在 cupolas
    # 产品、svc_common 机制核与产品壳 daemon 面三者齐备之后挂载；
    # 任一缺失即不装配（fail-closed，仅警告不产出该 daemon）。链接白名单
    # 收集（cupolas_d / airy_security_dome）随构建位由本块自持，daemons
    # 目录不感知。
    if(TARGET cupolas AND TARGET svc_common
       AND EXISTS "${CUPOLAS_SRC_DIR}/daemon/CMakeLists.txt")
        set(AGENTRT_DAEMONS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/daemons")
        set(AGENTRT_COMMONS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/commons")
        add_subdirectory("${CUPOLAS_SRC_DIR}/daemon" cupolas_d)
        airy_linkgate_collect(cupolas_d)
        airy_linkgate_collect(airy_security_dome)
    else()
        airy_print_warn("cupolas_d not assembled (requires cupolas product + svc_common core + product-shell daemon/)")
    endif()

    if(BUILD_GATEWAY AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/gateway/CMakeLists.txt")
        add_subdirectory(gateway)
    else()
        airy_print_warn("gateway module not found or disabled")
    endif()

    if(BUILD_HEAPSTORE AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/heapstore/CMakeLists.txt")
        add_subdirectory(heapstore)
    else()
        airy_print_warn("heapstore module not found or disabled")
    endif()

    # 产品化交互式 CLI（GCCP 意图确认 + 工作大厅 + agent 驱动闭环）
    if(BUILD_CLI AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tools/airy_cli/CMakeLists.txt")
        add_subdirectory(tools/airy_cli)
    else()
        airy_print_warn("airy_cli module not found or disabled")
    endif()

    # 依赖图门禁工具：commons 子域依赖声明 + Kahn 拓扑排序 +
    # 环检测（fail-closed）+ 依赖图报告；复用 taskflow graph_engine。
    # 0.1.19 M5-3：执行器已迁出至顶层 tools 仓（v0.1.4 由 devtools 更名），
    # 经跨仓 add_subdirectory 纳入；commons 源根经父作用域变量传入。
    # tools 落点候选（与 verify_release_gates.sh 的 _tools 取值同源）：
    # 本地伞仓 <hub>/tools、同层 <agent-workload>/tools、CI 取料 _tools。
    set(AIRY_TOOLS_CANDS
        "${CMAKE_CURRENT_SOURCE_DIR}/../../tools"
        "${CMAKE_CURRENT_SOURCE_DIR}/../tools"
        "${CMAKE_CURRENT_SOURCE_DIR}/_tools")
    set(AIRY_DEPGRAPH_DIR "")
    foreach(_troot IN LISTS AIRY_TOOLS_CANDS)
        if(EXISTS "${_troot}/airy_depgraph/CMakeLists.txt")
            set(AIRY_DEPGRAPH_DIR "${_troot}/airy_depgraph")
            break()
        endif()
    endforeach()
    if(BUILD_COMMONS AND BUILD_ATOMS AND AIRY_DEPGRAPH_DIR)
        set(AIRY_DEPGRAPH_COMMONS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/commons")
        add_subdirectory("${AIRY_DEPGRAPH_DIR}" tools/airy_depgraph)
        # M1-1b：airy_depgraph 配置完成后安装链接白名单门禁（gateway 系
        # 禁链 coreloopthree/cognition，fail-closed）
        airy_linkgate_install_checks()
    else()
        airy_print_warn("airy_depgraph module not found or disabled")
    endif()

    # 内置技能插件（tool_d 插件域）：源码树/发行装配存在 ecosystem 时随主
    # 构建产出并安装到 <prefix>/ecosystem/plugins/<name>/，与 tool_d 扫描
    # 目录一致；缺席（如仅叶子子模块的门禁构建）不阻断。
    set(AIRY_PLUGIN_SRC_DIR "")
    if(AIRY_BUILD_PLUGINS)
        foreach(_proot IN ITEMS
                "${CMAKE_CURRENT_SOURCE_DIR}/../ecosystem/skills/plugins"
                "${CMAKE_CURRENT_SOURCE_DIR}/agent-workload/ecosystem/skills/plugins")
            if(EXISTS "${_proot}/CMakeLists.txt")
                set(AIRY_PLUGIN_SRC_DIR "${_proot}")
                break()
            endif()
        endforeach()
    endif()
    if(AIRY_PLUGIN_SRC_DIR)
        set(TOOL_D_INCLUDE_DIR
            "${CMAKE_CURRENT_SOURCE_DIR}/daemons/tool_d/src/plugin")
        set(AIRY_PLUGINS_REQUIRED ON)
        if(TARGET cjson AND NOT CJSON_LIBRARY)
            set(CJSON_LIBRARY cjson)
        endif()
        add_subdirectory("${AIRY_PLUGIN_SRC_DIR}"
            "${CMAKE_BINARY_DIR}/ecosystem-plugins")
        airy_print_ok("Built-in skill plugins included (${AIRY_PLUGIN_SRC_DIR})")
    else()
        airy_print_info("Built-in skill plugins skipped (ecosystem absent or disabled)")
    endif()

    # toolkit 包含多种语言 SDK，需要特殊处理
    if(BUILD_TOOLKIT)
        airy_print_info("Toolkit modules require additional configuration for each language SDK")
    endif()

    # 创建聚合目标（目标名按各子目录实际定义：
    #   atoms→airy_atoms、commons→airy_commons、cupolas→cupolas、
    #   daemons→各 daemon 可执行文件（无统一 agentrt_daemons 目标）、
    #   gateway→gateway 库、heapstore→airy_heapstore）
    add_custom_target(agentrt-all
        DEPENDS
            $<IF:$<TARGET_EXISTS:airy_atoms>,airy_atoms,>
            $<IF:$<TARGET_EXISTS:airy_commons>,airy_commons,>
            $<IF:$<TARGET_EXISTS:cupolas>,cupolas,>
            $<IF:$<TARGET_EXISTS:gateway>,gateway,>
            $<IF:$<TARGET_EXISTS:airy_heapstore>,airy_heapstore,>
            $<IF:$<TARGET_EXISTS:svc_common>,svc_common,>
        COMMENT "Build all AgentRT core components (atoms/commons/cupolas/gateway/heapstore/svc_common)"
    )

    # 安装头文件（仅装公共头，排除 .c 与内部头）
    # corekern 内核头移出发布安装面——
    # 内核机制只被 daemon 服务面访问，客户端/下游不消费内核头；agent-linux
    # 的 uapi 头经其自身发行渠道交付。
    install(DIRECTORY atoms/coreloopthree/include/ DESTINATION include/agentrt/coreloopthree)
    install(DIRECTORY atoms/syscall/include/ DESTINATION include/agentrt/syscall)
    install(DIRECTORY commons/utils/memory/ DESTINATION include/agentrt/commons/memory
            FILES_MATCHING PATTERN "*.h" PATTERN "*_internal.h" EXCLUDE)
    install(DIRECTORY commons/utils/string/ DESTINATION include/agentrt/commons/string
            FILES_MATCHING PATTERN "*.h" PATTERN "*_internal.h" EXCLUDE)
    install(DIRECTORY commons/utils/logging/ DESTINATION include/agentrt/commons/logging
            FILES_MATCHING PATTERN "*.h" PATTERN "*_internal.h" EXCLUDE)

    airy_print_ok("AgentRT core components configuration complete")

    # 测试组件（可选）
    if(BUILD_TESTS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/CMakeLists.txt")
        add_subdirectory(tests)
    endif()

    # 集成测试：当从伞仓构建时，包含 tools（由 devtools 改名）中的
    # 连接线集成测试（8 条 C-L 测试 + 端到端测试）。落点与 depgraph 同源
    # （AIRY_TOOLS_CANDS），CI 取料为 _tools。
    set(AIRY_INTEG_DIR "")
    foreach(_troot IN LISTS AIRY_TOOLS_CANDS)
        if(EXISTS "${_troot}/tests/integration/c/CMakeLists.txt")
            set(AIRY_INTEG_DIR "${_troot}/tests/integration/c")
            break()
        endif()
    endforeach()
    if(BUILD_TESTS AND AIRY_INTEG_DIR)
        # tools 仓与 agentrt 的相对深度随取料落点变化（伞仓 ../../tools、
        # CI _tools），RT 源根由本层下发，测试侧不自行推导。
        set(AIRY_INTEG_RT_ROOT "${CMAKE_CURRENT_SOURCE_DIR}")
        add_subdirectory("${AIRY_INTEG_DIR}" integration_c_tests)
        airy_print_ok("Integration tests (${AIRY_INTEG_DIR}) included — 8 C-L link tests + E2E")
    else()
        airy_print_info("Integration tests skipped: tools/tests/integration/c not found (standalone agentrt build)")
    endif()
endif()

# 安装配置
if(AIRY_BUILD_ALL)
    # 安装许可证文件
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/LICENSE")
        install(FILES LICENSE DESTINATION share/licenses/agentrt)
    endif()

    # 安装README文件
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/README.md")
        install(FILES README.md DESTINATION share/doc/agentrt)
    endif()
endif()

# 包生成支持
include(InstallRequiredSystemLibraries)

# 安装期依赖部署（Windows + vcpkg）：构建期 applocal 已在文首关闭，这里是
# 唯一的依赖部署点。对安装树 bin/ 下每个 PE 二进制串行执行一次 z-applocal，
# 使发行包（zip 取自安装树）自含 vcpkg 运行时 DLL。串行执行天然消除共享
# 输出目录的并发写；以安装树实物为输入，不存在"构建树有、包内没有"的偏差。
# 任一二进制部署失败即 FATAL_ERROR（fail-closed）：缺依赖的包在干净 Windows
# 上根本起不来，与其发出去不如构建失败。
if(WIN32 AND DEFINED Z_VCPKG_EXECUTABLE AND DEFINED VCPKG_INSTALLED_DIR)
    set(VCPKG_INSTALLED_BIN "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/bin")
    file(WRITE "${CMAKE_BINARY_DIR}/airy-applocal-install.cmake.in" [==[
# 由根 CMakeLists.txt 生成，勿手改。@ONLY 只替换 @VAR@，${} 留到安装期求值。
file(GLOB _airy_pe "${CMAKE_INSTALL_PREFIX}/bin/*.exe")
set(_airy_src_bin "@VCPKG_INSTALLED_BIN@")
if(NOT EXISTS "${_airy_src_bin}")
    string(REGEX REPLACE "/bin/?$" "/debug/bin" _airy_src_bin "${_airy_src_bin}")
endif()
foreach(_airy_bin IN LISTS _airy_pe)
    get_filename_component(_airy_name "${_airy_bin}" NAME)
    execute_process(
        COMMAND "@Z_VCPKG_EXECUTABLE@" z-applocal
                "--target-binary=${_airy_bin}"
                "--installed-bin-dir=${_airy_src_bin}"
        RESULT_VARIABLE _airy_rc
        OUTPUT_VARIABLE _airy_out
        ERROR_VARIABLE _airy_err)
    if(NOT _airy_rc EQUAL 0)
        message(FATAL_ERROR "applocal 失败: ${_airy_name} (rc=${_airy_rc}) ${_airy_err}")
    endif()
endforeach()
message(STATUS "applocal: bin/ 依赖部署完成 (${_airy_src_bin})")
]==])
    configure_file("${CMAKE_BINARY_DIR}/airy-applocal-install.cmake.in"
        "${CMAKE_BINARY_DIR}/airy-applocal-install.cmake" @ONLY)
    install(SCRIPT "${CMAKE_BINARY_DIR}/airy-applocal-install.cmake")
    airy_print_info("Windows install-time applocal: ${VCPKG_INSTALLED_BIN}")
endif()

set(CPACK_SET_DESTDIR ON)
set(CPACK_PACKAGE_NAME "AgentRT")
set(CPACK_PACKAGE_VENDOR "SPHARX")
set(CPACK_PACKAGE_VERSION ${PROJECT_VERSION})
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "Intelligent Agent Runtime Platform")
set(CPACK_PACKAGE_DESCRIPTION_FILE "${CMAKE_CURRENT_SOURCE_DIR}/README.md")
set(CPACK_PACKAGE_CONTACT "support@spharx.com")
set(CPACK_DEBIAN_PACKAGE_MAINTAINER "SPHARX <support@spharx.com>")
set(CPACK_PACKAGE_DESCRIPTION_FILE "${CMAKE_CURRENT_SOURCE_DIR}/README.md")
set(CPACK_RESOURCE_FILE_LICENSE "${CMAKE_CURRENT_SOURCE_DIR}/LICENSE")

if(WIN32)
    set(CPACK_GENERATOR "ZIP;NSIS")
else()
    set(CPACK_GENERATOR "TGZ;DEB")
endif()

include(CPack)

# 为所有测试设置 sanitizer 环境变量
# 使用 CMake 的 CMAKE_TEST_LAUNCHER 或在子目录的 CMakeLists.txt 中设置 set_tests_properties
# 最可靠的方式：创建一个 wrapper 脚本，但更简单的是直接在 shell 中设置环境变量
# 这里我们通过 configure_file 生成一个 ctest 包装脚本
if(BUILD_TESTS AND ENABLE_SANITIZERS AND NOT MSVC)
    configure_file(
        "${CMAKE_CURRENT_SOURCE_DIR}/cmake/ctest_wrapper.sh.in"
        "${CMAKE_BINARY_DIR}/run_tests.sh"
        @ONLY
    )
    airy_print_info("Test wrapper script: ${CMAKE_BINARY_DIR}/run_tests.sh")
endif()

# 系统性修复（v6.1）：Release 构建全局 -DNDEBUG 会把 assert() 编译为 no-op，
# 导致全部单元测试的断言失效——测试"通过"只是未崩溃的假象。
# 对所有测试目标强制 -UNDEBUG，恢复断言有效性（生产 target 不受影响）。
# 测试 target 判定不依赖命名约定：名字前缀兜底（覆盖定义在产品目录的
# 测试，如 protocols 的 test_*_adapter），定义目录位于 tests 树为
# 主判据（覆盖 svc_*/benchmark_*/heapstore_benchmark 等非标命名）。
if(BUILD_TESTS)
    function(airy_undef_ndebug_for_tests _dir)
        get_property(_tgts DIRECTORY "${_dir}" PROPERTY BUILDSYSTEM_TARGETS)
        foreach(_tgt IN LISTS _tgts)
            # 跳过 alias/imported target（以 :: 结尾），仅处理可编译目标
            if(_tgt MATCHES "::" )
                continue()
            endif()
            get_target_property(_type "${_tgt}" TYPE)
            if(_type STREQUAL "INTERFACE_LIBRARY")
                continue()
            endif()
            get_target_property(_srcdir "${_tgt}" SOURCE_DIR)
            if(_tgt MATCHES "^(test_|integ_|check_)" OR _srcdir MATCHES "/tests(/|$)")
                target_compile_options("${_tgt}" PRIVATE -UNDEBUG)
                set_property(GLOBAL APPEND PROPERTY AIRY_ASSERT_TARGETS "${_tgt}")
            endif()
        endforeach()
        get_property(_subs DIRECTORY "${_dir}" PROPERTY SUBDIRECTORIES)
        foreach(_sub IN LISTS _subs)
            airy_undef_ndebug_for_tests("${_sub}")
        endforeach()
    endfunction()
    airy_undef_ndebug_for_tests("${CMAKE_CURRENT_SOURCE_DIR}")
    # 自证：机制只改编译选项，一旦判定条件或目录遍历失效就会静默退化为
    # 「Release 下断言全灭」，而这正是它要消除的假绿灯。命中数为 0 即配置失败。
    get_property(_assert_tgts GLOBAL PROPERTY AIRY_ASSERT_TARGETS)
    list(LENGTH _assert_tgts _assert_n)
    if(_assert_n EQUAL 0)
        message(FATAL_ERROR "no test target matched -UNDEBUG injection: assert() would be a no-op in Release")
    endif()
    airy_print_info("Test targets: assert() re-enabled via -UNDEBUG (${_assert_n} targets)")
endif()

# 自定义目标：清理构建
add_custom_target(clean-all
    COMMAND ${CMAKE_COMMAND} -E remove_directory ${CMAKE_BINARY_DIR}
    COMMAND ${CMAKE_COMMAND} -E remove_directory ${CMAKE_CURRENT_BINARY_DIR}/_deps
    COMMENT "Cleaning all build artifacts"
)

# 构建后信息
airy_print_ok("AgentRT v${PROJECT_VERSION} configured successfully!")
airy_print_info("  Build directory: ${CMAKE_BINARY_DIR}")
airy_print_info("  Install prefix:  ${CMAKE_INSTALL_PREFIX}")
airy_print_info("Next steps:")
airy_print_info("  cmake --build . --config Release   # Build")
airy_print_info("  cmake --install . --config Release # Install")
airy_print_info("  ctest --output-on-failure          # Test")

# 检查常见问题
if(MSVC AND CMAKE_C_STANDARD EQUAL 11)
    airy_print_warn("MSVC may have limited C11 support. Consider Visual Studio 2019+.")
endif()

if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/atoms/CMakeLists.txt")
    airy_print_warn("atoms/CMakeLists.txt not found - atoms module may not build correctly")
endif()

if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/commons/CMakeLists.txt")
    airy_print_warn("commons/CMakeLists.txt not found - commons module may not build correctly")
endif()
