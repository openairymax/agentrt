<!-- SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0 -->
<!-- Copyright (c) 2025-2026 SPHARX Ltd. All Rights Reserved. -->

# AgentRT `.github/` — 自动化与发布工程

> 本目录承载 AgentRT 仓库的自动化工程：跨平台构建与测试、静态质量门禁、
> sanitizer 检测、契约代码生成校验、发布流水线、发布前真机核验与公开托管
> 平台同步。
>
> 想**安装或使用** AgentRT，请看仓库根 [README](../README.md) /
> [简体中文](../README_zh.md)；
> 想**参与开发**，请看 [CONTRIBUTING](../CONTRIBUTING.md)；
> 发现**安全漏洞**，请按 [SECURITY](../SECURITY.md) 的私密上报流程处理，
> 不要直接开公开 issue。

## 自动化在做什么

AgentRT 的每一次提交与每一个版本发布都由这里的流水线驱动：

- **每次 push / pull request**：在 Linux、macOS、Windows 上自动构建并运行
  门禁测试，同时执行静态质量门禁与 sanitizer（ASan/UBSan）检测，保证合入
  即绿；
- **每个版本 tag**：自动触发完整发布流水线——跨平台并行构建 → 自包含打包 →
  在无任何开发依赖的干净环境安装并启动核验 → 签名后对外发布；
- **macOS 正式发布出口**：额外在干净 macOS 宿主机上做一次真机核验，确认安装
  包不依赖构建机的私有环境也能完整启动 daemon 群。

门禁与发布共用同一套构建与打包逻辑，避免“两条线各写一份而漂移”。

所有 CI、质量门禁与发布脚本的唯一真源在 `.github/scripts/` 的分层目录中。
工作流按快照物化 `tools` 时，通过 `.github/scripts/dataset/sync-ci-tools.sh` 将
`quality/release/verify/pipeline/git` 同步到兼容位 `tools/scripts/{ci,git}`，
不在大伞仓 tools 仓维护第二份副本。

## 目录结构

```
.github/
├── workflows/              # 流水线编排：触发条件 × 任务拓扑
├── actions/                # 可复用的复合动作（一目录一 action.yml，门禁与发布共用）
├── scripts/                # 流水线脚本唯一真源（按职责分层，根目录零散落文件）
│   ├── bootstrap/          # 宿主依赖与工具链准备（apt、macOS/gate 依赖）
│   ├── dataset/            # 输入 pin、子模块、数据集装配与 tools 兼容位同步
│   ├── checks/             # 工作流策略、门禁调用面、控制面结构等静态检查
│   ├── reports/            # 失败日志回传与门禁报告
│   ├── quality/            # quality-gate 编排、标准映射、策略规则、门禁与基线
│   ├── release/            # 发布构建、打包、干净环境核验、发布与镜像同步
│   ├── verify/             # SSoT 与契约/安全验证
│   ├── pipeline/           # 通用 CI build/deploy/test 执行器
│   └── git/                # 提交规则与本地钩子
├── docker/                 # 交叉编译工具链镜像（钉版，qemu 腿使用）
├── g1-symbol-baseline.txt  # 公开符号基线（Gate 26 判据输入，SSoT）
└── README.md               # 本目录唯一的模块说明文档
```

`.github/scripts` 根目录不得散落脚本，新增脚本必须归入上述职责目录；
`check-ci-layout.py` 在 Quality Gates 的 ci-consistency 作业中强制校验目录
分层、action 清单与引用可达性、脚本路径存在性以及 `.github` 文档边界。

本目录除 `.github/README.md` 外不存放散落说明文档；门禁判据输入（
`g1-symbol-baseline.txt` 与本目录下的 `degraded-gates.txt` /
`required-jobs.yml` / `test-parity-*.txt`）是配置数据，不是文档。
层界白名单位于 `cmake/link-whitelist.txt`，与 `cmake/airy_linkgate.cmake`
同目录维护。

### 版本与发布正文来源

- **版本真源**：`agent-workload/VERSION`（伞仓根）。本地伞仓构建经
  `../VERSION` 解析；agentrt 独立检出时由 `lf-gate-fixture` 的
  `agent_workload_sha` pin 触发 `dataset/materialize-version.sh` 物化
  `agent-workload/VERSION`，缺失 fail-closed。
- **发布正文**：不再维护仓库根 `CHANGELOG.md`。发布 tag 须为 annotated tag，
  注释正文携带 `## 概述` / `## 说明` / `## 其他` 三段；发布链由
  `release/extract-release-notes.sh` 从 tag 注释抽取，已发布版本回退
  `latest/manifest.stable.json` 的 `releases.<version>.notes`。

### 自动化一览

| 工作流 | 何时运行 | 做什么 |
|---|---|---|
| **Build & Test** | push（main）/ pull_request / 手动触发 | Linux、macOS、Windows 三平台构建与门禁测试（含覆盖率门禁） |
| **Quality Gates** | push（main，忽略纯文档改动）/ pull_request / 手动触发 | 静态质量门禁套件：编码规则、安全扫描、版本一致性、头文件健康度、ABI 冻结等，fail-closed |
| **Sanitizers (ASan/UBSan)** | push（main）/ pull_request / 手动触发 | 以 ASan/UBSan 插桩构建核心目标子集并运行测试，fail-closed |
| **Codegen Checks** | push / pull_request / 手动触发 | 校验 syscall 契约（`atoms/syscall/include/syscall.xml`）与生成代码不漂移 |
| **Toolchain Images** | 手动触发；或 main 分支上工具链镜像定义变更时 | 构建并推送钉版交叉编译工具链镜像（qemu 交叉腿使用） |
| **Release** | `v*` tag 推送 / 手动触发 | 跨平台构建 → 打包 → 干净环境核验 → 三段式发布（见下文） |
| **macOS Clean-Host** | 手动触发 | 在干净 macOS 真机上按普通用户流程离线安装并完整启动核验（arm-64 / x86-64 两腿） |
| **Mirror Sync** | push（main 与 `v*` tag）/ 托管平台 webhook / 手动触发 | 主仓与叶子子模块的源码及 tag 单向同步到镜像托管平台 |
| **Mirror Release Artifacts** | 手动触发 / 托管平台 webhook | 历史版本二进制产物回填到 GitHub / Gitee Releases |

> Release 覆盖 9 个平台：Linux x86-64 / x86-32 / arm-64 / arm-32 / riscv-64，
> macOS arm-64 / x86-64，Windows x86-64 / x86-32。RISC-V 腿在 focal amd64 宿主
> 上交叉编译（不做全模拟），产物经 qemu-user 冒烟后进入发行矩阵。

发布是“fail-closed”的：任一平台构建失败、或干净环境无法安装/启动，都会阻断
发布，不会产出带病制品。

## 跨仓流水线边界（谁编译谁测试）

四个仓各有一条 `.github/workflows/`，边界按“谁拥有该语言/装配，谁编译并测试”
划分，不重复构建同一份源码：

- **叶子语言单元**在自己仓内编译并跑测试：`sdk`（Python 包 + Rust TUI）、
  `ecosystem`（Python 策略载荷）。
- **装配仓只验装配**：`products` 校验 pin 可达、gitlink 与 `.gitmodules` 一致、
  模块目录非空、C 源码面存在；产品件的真实编译与测试不在这里重复。
- **机制核与产品件的真实编译、跨平台测试与发行**只在 `agentrt`：C 构建系统
  把叶子子模块（atoms/commons/daemons/gateway/heapstore/protocols）与
  `products` 装配件（cupolas/gateway-dispatch/…）编成同一套二进制，`build-test`
  四腿（Linux 覆盖 / Linux canary-off / macOS / Windows）承担测试面。

| 仓 | 流水线 | 作业数 | 编译面 | 测试/门禁面 |
|---|---|---|---|---|
| `agentrt` | Build & Test | 4 | 全部叶子 + `products` 装配件（C） | 四腿构建、ctest、覆盖率、Windows 安装烟测 |
| `agentrt` | Quality Gates | 4 | —（复用构建缓存） | 伞仓 46 门 + 发布门禁 + actionlint + 一致性 |
| `agentrt` | Release（三段） | 3 / 5 / 3 / 3 | 九平台矩阵（Linux 5 / macOS 2 / Windows 2） | 干净环境安装核验、签名、三端发布 |
| `agentrt` | Sanitizers / Codegen / 其余 | 各 1~3 | 插桩子集 / 生成代码 | ASan+UBSan / 契约一致性 / 审计与同步 |
| `sdk` | CI | 2 | sdk-python、tui（`cargo check --locked`） | pytest 全量、Rust 编译面 |
| `ecosystem` | CI | 2 | 五模块语法面（`compileall`） | YAML/JSON 解析、四模块 pytest |
| `products` | CI | 1 | 不编译（仅 C 源码面存在性） | pin/gitlink/非空/一致性 |

每个仓遵守同一条失败域规则：**1 失败域 = 1 作业，单文件作业数 ≤5**；超出时用
矩阵腿或可复用工作流合并，而不是继续堆作业。跨仓判据（如 `products` 的 pin、
`sdk/tui` 的启动器）由 `agentrt` 门禁按同一 pin 取料校验，避免两份副本各自
定义“什么算对”。

## 一个版本是怎么发布的

1. 维护者打出版本 annotated tag（如 `v0.1.15`）——**tag 仅在真正创建发行版时打**
  （tag 经同步通道单向分发到各公开托管平台，避免无效冗余 tag）；tag 注释正文
  即公开发布说明，须满足三段式与行数契约，发布预检会先行校验；
2. Release 流水线并行构建全平台产物，打包为**自包含**安装包；
3. 在干净环境（Linux 容器 / macOS 宿主机）按普通用户流程离线安装、启动完整
   daemon 群并做端到端冒烟，覆盖升级与回滚路径；
4. 全部通过后进入三段式发布（任一环节幂等，可安全重跑）：
   - **finalize-dist**：对发布目录一次性签名（cosign 制品签名 + manifest +
     GPG asc），生成三端共享的规范签名集，不再重签；
   - **publish-mirror**：GitHub Releases **快通道先行**（数分钟内可见）；
     Gitee 由独立任务后台幂等镜像，不阻塞发布；
   - **publish-atomgit**：慢通道上传 + `latest/` 指针切换——**指针只在上传
     完成后才提交**，安装器/更新器永远指向已就绪的制品。

可见顺序语义：GitHub 先行 → AtomGit（SSoT）并行补齐 → Gitee 后台镜像。
发布面以 [AtomGit](https://atomgit.com/openairymax/agentrt) 为权威源
（SSoT）：资产与清单以 AtomGit 为基准，GitHub/Gitee 是镜像下载面（字节
同源）。镜像通道幂等，重跑安全。正式发布出口的干净 macOS 真机核验见上表
macOS Clean-Host。

## 参与贡献

欢迎以 pull request 提交修复与改进。每个 PR 会自动运行上述门禁，全部通过才可
合入；请保持提交说明简短清晰（一个 PR 一个逻辑变更）。需要跨平台验证的任务
由流水线完成，无需贡献者自备 macOS / Windows 机器。

- 从哪改起：见各叶子仓库与 [CONTRIBUTING](../CONTRIBUTING.md)；
- 安全问题：严格走 [SECURITY](../SECURITY.md) 私密上报流程。
