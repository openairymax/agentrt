# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# airy_version.cmake —— 独立构建产品的版本 SSoT 解析单一实现。
#
# 版本权威文件为伞仓 VERSION：本地伞仓布局在 agentrt 上层 ../VERSION，
# CI 独立检出的物化布局在 agentrt/agent-workload/VERSION。各产品仓
# standalone preamble 共用 airy_load_ver()，避免各自复制搜索顺序造成
# 版本漂移；缺失/非法一律 FATAL_ERROR（DT-13 大声失败，不回退硬编码）。

function(airy_load_ver)
    set(_file "")
    foreach(_cand
            "$ENV{AIRY_RT_VERSION_FILE}"
            "${AIRY_RT_VERSION_FILE}"
            "${AGENTRT_ROOT}/../VERSION"
            "${AGENTRT_ROOT}/agent-workload/VERSION"
            "${AGENTRT_ROOT}/VERSION")
        if("${_file}" STREQUAL "" AND NOT "${_cand}" STREQUAL ""
           AND EXISTS "${_cand}")
            set(_file "${_cand}")
        endif()
    endforeach()
    if("${_file}" STREQUAL "")
        message(FATAL_ERROR
            "版本 SSoT 缺失：未找到 ${AGENTRT_ROOT}/../VERSION 或 ${AGENTRT_ROOT}/agent-workload/VERSION")
    endif()
    file(STRINGS "${_file}" _raw LIMIT_COUNT 1)
    string(STRIP "${_raw}" _raw)
    if(NOT _raw MATCHES "^[0-9]+\\.[0-9]+\\.[0-9]+")
        message(FATAL_ERROR "版本 SSoT 非法：VERSION 内容 '${_raw}' 不符合 X.Y.Z")
    endif()
    string(REGEX REPLACE "([0-9.]+).*" "\\1" _num "${_raw}")
    if(NOT _num)
        message(FATAL_ERROR "版本 SSoT 非法：无法从 VERSION ('${_raw}') 解析数字版本")
    endif()
    set(AIRY_VERSION_RAW "${_raw}" PARENT_SCOPE)
    set(AIRY_VERSION_NUM "${_num}" PARENT_SCOPE)
    set(AIRY_VERSION_FILE "${_file}" PARENT_SCOPE)
endfunction()
