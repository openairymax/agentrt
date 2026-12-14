// SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
// SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0

/**
 * @file airy_cli_boot.h
 * @brief CLI 启动阶段接口：终端装配、模型页头、网关探针、自愈守护。
 *
 * 自 main.c 入口阶段化拆出（0.1.21 G24）：启动期副作用集中在本域，
 * main() 只编排调用顺序，不实现装配细节。
 */

#ifndef AIRY_CLI_BOOT_H
#define AIRY_CLI_BOOT_H

#ifdef __cplusplus
extern "C" {
#endif

/* 终端装配：改性点、主题、标题、路径、日志级别与 SIGINT 取消钩子。 */
void cli_boot_term(void);

/* 模型面：三档模型名装载到页头与系统横幅。 */
void cli_boot_models(void);

/* 网关可达性探针（证据走 stderr，避免被模块日志级别静默）。 */
void cli_boot_probe(void);

/* 自愈守护：按 AIRY_SELF_HEAL[_AGENTS] 显式开关接管守护生命周期。 */
void cli_boot_heal(void);

/* 交互宿主选择：stdio 双侧均为 TTY 才可交给全屏 TUI。 */
int cli_stdio_tty(void);

#ifdef __cplusplus
}
#endif

#endif /* AIRY_CLI_BOOT_H */
