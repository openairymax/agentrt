# AirymaxRT— AI Agent Runtime Platform Engineering

> An OS-grade runtime substrate for AI agent teams — the layer that standardises
> how agents think, act, remember, and talk to each other, in the same way a
> container runtime standardises how services are packaged and scheduled.

**Language:** English | [简体中文](README_zh.md)

[![AtomGit](https://atomgit.com/openairymax/agentrt/star/badge.svg)](https://atomgit.com/openairymax/agentrt)
[![GitHub stars](https://img.shields.io/github/stars/openairymax/agentrt?style=flat&logo=github&label=stars)](https://github.com/openairymax/agentrt)
[![Gitee stars](https://gitee.com/openairymax/agentrt/badge/star.svg?theme=white)](https://gitee.com/openairymax/agentrt/stargazers)
[![Release](https://img.shields.io/github/v/release/openairymax/agentrt?style=flat&label=release)](https://github.com/openairymax/agentrt/releases)
[![C11](https://img.shields.io/badge/C11-00599C?style=flat&logo=c&logoColor=white)](https://en.cppreference.com/w/c/11)
[![License](https://img.shields.io/badge/license-AGPL--3.0%20%7C%20Apache--2.0-4a90d9?style=flat)](LICENSE)  

[![macOS](https://img.shields.io/badge/macOS-000000?style=flat&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Linux](https://img.shields.io/badge/Linux-FCC624?style=flat&logo=linux&logoColor=black)](https://www.kernel.org)
[![Windows](https://img.shields.io/badge/Windows-0078D6?style=flat&logo=windows&logoColor=white)](https://www.microsoft.com/windows)
[![AirymaxOS](https://img.shields.io/badge/AirymaxOS-000000?style=flat)](https://atomgit.com/openairymax/agent-linux)
[![x86](https://img.shields.io/badge/x86-494B4D?style=flat)](https://en.wikipedia.org/wiki/X86)
[![ARM](https://img.shields.io/badge/ARM-494B4D?style=flat&logo=arm&logoColor=white)](https://www.arm.com)
[![RISC-V](https://img.shields.io/badge/RISC--V-494B4D?style=flat&logo=riscv&logoColor=white)](https://riscv.org)

---

## Overview

**AgentRT** (full name **AirymaxAgentRT**) is the runtime layer of the Airymax
platform. It provides the mechanisms an agent team needs in order to run for a
long time on real hardware:

- a micro-kernel core with scheduling, syscalls and memory primitives,
- a three-stage cognitive loop (cognition → execution → memory),
- layered session and cross-session memory,
- a four-layer security dome that fails closed by default,
- an IPC and agent-to-agent protocol stack,
- a single gateway process that speaks HTTP / WebSocket / SSE / MCP / A2A /
  OpenAI and translates to JSON-RPC 2.0,
- a fleet of long-running daemons that orchestrate all of the above,
- a command-line interface and a terminal UI for interactive use.

Everything is written in C11 with language bindings for Python, Go, Rust and
TypeScript. The runtime is designed so that a single laptop and a multi-agent
deployment use exactly the same programming model.

This repository is the **release aggregate** for the runtime. The individual
components are maintained in their own repositories and are wired in as git
submodules, pinned to the exact commit that shipped with each release, so that
any published version can be reproduced commit for commit.

## Installation

### Linux and macOS

One command, no compilation required. The installer detects the platform,
downloads the matching prebuilt package, and verifies it:

```bash
curl -fsSL https://atomgit.com/openairymax/agentrt/releases/download/latest/install.sh | bash
```

The script is shipped with each release. When the downloaded script is saved
to a file and executed from disk, the installer self-updates to the newest
version.

Note: pipe into `bash`, not `sh` — `sh` (dash) does not forward positional
arguments, so `--prefix`, `--channel` and similar flags would be silently
dropped.

### Windows

A native PowerShell installer is published for x86-64 and x86-32:

```powershell
irm https://atomgit.com/openairymax/agentrt/releases/download/latest/install.ps1 | iex
```

### npm

A thin wrapper package is published for Node.js users:

```bash
npm install -g @openairymax/agentrt
```

The package carries no install logic of its own: it locates an existing
install first, and otherwise delegates to the same `install.sh` /
`install.ps1` release assets above (Windows hand-off uses PowerShell).

### Options

Append flags after `| bash -s --` (or pass them directly when running the
script from a file):

```bash
# Custom install prefix (default: $HOME/.airymaxrt); first bootstrap only
... | bash -s -- --prefix "$HOME/.airymaxrt"

# Install from a release candidate instead of the stable channel
... | bash -s -- --channel rc

# Force a clean reinstall (clears the download cache, stops running daemons)
... | bash -s -- --reinstall

# Uninstall; add --keep-data to retain your memory data
... | bash -s -- --uninstall
```

`--prefix` is meaningful only for the **first bootstrap install**: at that
point there is no install root to infer from, so you must supply it. Once the
root is on disk (recorded in `<root>/config/install.env`), the launcher
resolves it on its own, so `airymaxrt update`, `airymaxrt uninstall` and
`--reinstall` all act on the installation they belong to — they neither need
nor should carry `--prefix`.

```bash
airymaxrt update            # updates the custom-path install in place
airymaxrt update --check    # check only, change nothing
```

Note: re-running `curl … | bash` after you are already installed is a **fresh
install**, not an update — without `--prefix` it falls back to the default
`$HOME/.airymaxrt` and leaves you with a second copy. To update an existing
install, use `airymaxrt update`. If several copies are present on one machine,
`which airymaxrt` shows which one your shell resolves.

### Supported platforms

| Platform | Architectures published |
|----------|-------------------------|
| Linux | x86-64, x86-32, arm-64 (aarch64), arm-32 (armv7l), riscv-64 (riscv64) |
| macOS | arm-64 (Apple Silicon), x86-64 |
| Windows | x86-64, x86-32 |

Packages are `.tar.gz` on Linux and macOS, `.zip` on Windows. Architectures not
listed above are not part of the prebuilt matrix; build them from source.

### First run

Start the runtime and its services by launching the terminal UI:

```bash
airymaxrt                 # terminal UI (falls back to the CLI on a dumb terminal)
airymaxrt cli             # force the plain command-line front end
airymaxrt status          # what is running right now
airymaxrt doctor          # component health check
airymaxrt logs 100        # last 100 lines of the runtime log
airymaxrt logs llm_d      # the log of one particular daemon
```

`airymaxrt profile` reports or overrides the hardware-derived runtime profile
(`full`, `minimal` or `auto`). The installer picks the profile for you, and
`airymaxrt monitor --daemon` keeps watching: if you add RAM or a GPU later, the
features that were trimmed are restored automatically. On Windows the same
commands are available through `airymaxrt`.

## Core capabilities

| Capability | What it gives you |
|------------|-------------------|
| **Chat and task modes** | A conversational mode for dialogue and a task mode for complex work, both driven by the CLI and the terminal UI. The same instruction automatically enters a plan-then-execute loop when the job is large. |
| **Multi-agent collaboration** | One lead agent orchestrates several child agents, splitting work in parallel and merging results back. Agents interoperate over a documented protocol. |
| **Planning and reflection** | Ambiguous goals are clarified interactively, then compiled into an executable task graph that is scheduled. Execution self-reflects and re-dispatches on failure. |
| **Persistent memory** | A built-in free memory backend with L1 session-level and L2 cross-session tiers, supporting retrieval and forgetting. Pluggable commercial backends are available. |
| **Tool loop** | The chat loop exposes real tools such as `web_search` and `web_fetch` to the model, feeds results back as tool messages, and renders the final answer as markdown. |
| **Security dome** | Four layers: sandbox isolation, RBAC authorisation, input/output sanitisation, audit logging. The default posture is fail-closed. |
| **Unified gateway** | `gateway_d` translates HTTP, WebSocket, SSE, MCP, A2A and OpenAI transports into one JSON-RPC 2.0 stream, so external systems have exactly one entry point. |
| **Fifteen daemon processes** | Fourteen daemons in `daemons/` (gateway, supervisor, scheduling, agent execution, LLM bridging, tool dispatch, dual-think cognition, memory, marketplace, monitoring, notifications, channels, A2A, maths) plus the `cupolas_d` policy shell — started in dependency order and self-healing. |
| **Observability** | A global event stream, a task board and health monitoring, surfaced by `airymaxrt status` and `airymaxrt doctor` and written to per-daemon log files. |

## Architecture

AgentRT is layered, and each layer depends only on the layers beneath it. The
SDK layer binds back to the support layer at the top of the stack, which is why
the dependency graph is drawn as a cycle.

```
SDK Layer        — CLI, terminal UI, Python / Go / Rust / TypeScript bindings
Service Layer    — 14 daemons + cupolas_d policy shell            (daemons/, cupolas/)
Protocol Layer   — AgentsIPC and the A2A / A2T stacks             (protocols/)
Gateway Layer    — transports → JSON-RPC 2.0                      (gateway/)
Storage Layer    — heap-backed runtime persistence                (heapstore/)
Security Layer   — four-layer dome, policy decision and    (cupolas product)
                   enforcement points
Kernel Layer     — 5 atomic micro-kernel modules                  (atoms/)
Support Layer    — 32 cohesive utility modules + shared headers   (commons/)
```

- **Support layer (`commons`)** — the foundation every other layer builds on:
  logging, synchronisation, memory helpers, string handling, IPC helpers,
  configuration, observability, plus the authoritative type and error contracts.
- **Kernel layer (`atoms`)** — five atomic modules: `corekern` (init, lifecycle),
  `coreloopthree` (cognition → execution → memory loop), `syscall` (unified
  user/kernel-facing interface), `taskflow` (task graph and scheduling),
  `memory` (memory primitives and backends).
- **Security layer (`cupolas`)** — a policy decision point loads, distributes
  and rolls back policies; every daemon applies them locally through its own
  enforcement points, within seconds.
- **Storage layer (`heapstore`)** — persistence for runtime state, agent memory
  and transient data.
- **Gateway layer (`gateway`)** — protocol translation only, no business logic.
  It is the sole process boundary into the runtime.
- **Protocol layer (`protocols`)** — AgentsIPC with a fixed 128-byte message
  header for in-process and cross-process messaging, plus agent-to-agent (A2A)
  and agent-to-tool (A2T) stacks.
- **Service layer (`daemons`)** — the fourteen long-running processes that
  make the runtime an actual running system; the cupolas product adds its
  own `cupolas_d` policy shell, for fifteen daemon processes in a full install
  (0.1.19 §255).
- **SDK layer** — lives in the sibling [`sdk/`](../sdk) tree and re-exports the
  layers below to application developers.

## Repository layout

```
agentrt/
├── atoms/                # micro-kernel primitives (submodule)
├── commons/              # shared foundation library (submodule)
├── gateway/              # protocol gateway (submodule)
├── heapstore/            # heap-backed persistence (submodule)
├── protocols/            # AgentsIPC, A2A / A2T (submodule)
├── daemons/              # 14 runtime daemons (incl. supervisor_d) + framework (submodule)
├── cmake/                # build-system modules
├── scripts/              # installers: install.sh, install.ps1
├── tests/                # smoke tests and toolchain self-tests
├── tools/                # developer tooling (airy_cli, codegen)
├── latest/               # rolling release manifests and signing keys
├── LICENSES/             # third-party license texts (e.g. nghttp2 MIT)
└── CMakeLists.txt        # top-level build entry point
```

The version source of truth is `agent-workload/VERSION` at the umbrella root.
Standalone agentrt checkouts materialize that file in CI from a pinned commit;
builds and packages no longer keep a repository-root copy.

`dist/` is a local build-and-package staging directory. It is not part of the
repository.

## Components

Each component is developed in its own repository. Clone this repository
recursively to get all of them at the pinned revisions.

| Component | Repository | Responsibility |
|-----------|-----------|----------------|
| **atoms** | [openairymax/atoms](https://atomgit.com/openairymax/atoms) | Micro-kernel layer: `corekern`, `coreloopthree`, `syscall`, `taskflow`, `memory` |
| **commons** | [openairymax/commons](https://atomgit.com/openairymax/commons) | Type and error contracts, plus 32 cohesive utility modules |
| **cupolas** | [openairymax/cupolas](https://atomgit.com/openairymax/cupolas) | Four-layer security dome: policy decision point and enforcement points; hosts the `cupolas_d` daemon shell (0.1.19 §255) |
| **heapstore** | [openairymax/heapstore](https://atomgit.com/openairymax/heapstore) | Heap-backed runtime data persistence |
| **protocols** | [openairymax/protocols](https://atomgit.com/openairymax/protocols) | AgentsIPC (128-byte header), A2A and A2T protocol stacks |
| **gateway** | [openairymax/gateway](https://atomgit.com/openairymax/gateway) | HTTP / WS / SSE / MCP / A2A / OpenAI → JSON-RPC 2.0 |
| **daemons** | [openairymax/daemons](https://atomgit.com/openairymax/daemons) | `gateway_d`, `supervisor_d`, `agent_d`, `llm_d`, `tool_d`, `sched_d`, `think_d`, `mem_d`, `market_d`, `monit_d`, `notify_d`, `channel_d`, `a2a_d`, `maths_d` |

## Building from source

### Prerequisites

| Requirement | Minimum |
|-------------|---------|
| Operating system | Ubuntu 22.04+, macOS 13+, or Windows with MSVC |
| C compiler | GCC 11+ or Clang 14+ (C11) |
| Build tool | CMake 3.20+, Ninja (recommended) or Make |
| Libraries | SQLite3, cJSON, libcurl, OpenSSL; libmicrohttpd and libwebsockets for the gateway |
| Optional | Rust (terminal UI), Python 3 (bundled script runtime) |

On Windows, dependencies are most easily obtained through
[vcpkg](https://github.com/microsoft/vcpkg):
`sqlite3 cjson curl openssl zlib libmicrohttpd libwebsockets libevent nghttp2`.

### Steps

```bash
# 1. Clone with all components
git clone --recursive https://atomgit.com/openairymax/agentrt.git
cd agentrt

# 2. Configure — the build directory must live outside the source tree
cmake -S . -B ../agentrt-build -DCMAKE_BUILD_TYPE=Release

# 3. Build
cmake --build ../agentrt-build --parallel "$(nproc)"

# 4. Test
cd ../agentrt-build && ctest --output-on-failure
```

In-source builds are rejected: CMake raises a `FATAL_ERROR` if the build
directory is inside the source tree.

On Windows, add `-DBUILD_DAEMON=ON -DBUILD_CLI=ON` to the configure step if you
want the daemon fleet and the CLI; see the next section for why they are off by
default there.

### Key CMake options

| Option | Default | Description |
|--------|---------|-------------|
| `AIRY_BUILD_ALL` | `ON` | Build every AgentRT component |
| `BUILD_TESTS` | `ON` | Build unit tests and enable CTest |
| `BUILD_SHARED_LIBS` | `OFF` | Build shared libraries instead of static ones |
| `BUILD_ATOMS` / `BUILD_COMMONS` / `BUILD_CUPOLAS` / `BUILD_GATEWAY` / `BUILD_HEAPSTORE` | `ON` | Per-component build switches |
| `BUILD_DAEMON` | `ON` (POSIX), `OFF` (Windows) | Build the daemon fleet |
| `BUILD_CLI` | `ON` (POSIX), `OFF` (Windows) | Build the interactive CLI |
| `BUILD_TOOLKIT` | `OFF` | Build the language-SDK toolkit modules |
| `AIRY_WITH_MEMORYROVOL` | `ON` | Link the commercial MemoryRovol enhancement via the build bridge; skipped when the provider source is absent |
| `AIRY_COMPLIANCE_STRICT` | `ON` | Strict compliance mode; poisons unsafe functions such as `strcpy` |
| `ENABLE_SANITIZERS` | `OFF` | ASan + LSan + UBSan; enable explicitly when diagnosing memory bugs |
| `ENABLE_TSAN` | `OFF` | ThreadSanitizer; mutually exclusive with the above |
| `ENABLE_COVERAGE` | `OFF` | Code-coverage instrumentation |
| `WARNINGS_AS_ERRORS` | `OFF` | Treat compiler warnings as errors |

Released packages are built with sanitizers off. Turning `ENABLE_SANITIZERS` on
is a debugging aid, not a deployment setting.

## Releases and channels

- **Stable** is the default channel and the one the installer uses.
- **rc** carries release candidates for preview; interfaces may still change.
- **beta** is occasionally opened for targeted testing.

```bash
airymaxrt update              # move to the newest build on your channel
airymaxrt update --check      # report without changing anything
airymaxrt update --channel rc # switch channel
airymaxrt update --rollback   # return to the previously installed version
```

Each version ships with a GPG-signed manifest in [`latest/`](latest), which is
what the updater reads. Release history is published on
[Releases](https://github.com/openairymax/agentrt/releases).

The current release is **v0.1.21**. Highlights:

- Security defaults were tightened: the gateway denies external identities
  write and execute unless an ACL entry allows them, MCP and notification
  frames are uniformly JSON-escaped, and memory persistence clamps untrusted
  length fields.
- Sandbox resource limits and authorization signature verification are now
  mandatory rather than advisory, closing the paths where a misconfigured
  deployment silently ran unsandboxed.
- The channel and binding layers gained sharding, over-limit and
  allocation-failure rollback; scheduler backoff is capped in shift and driven
  by a monotonic clock, so long outages no longer distort retry timing.
- SSE delivers oversized events in fragments and terminates the stream while
  reaping child processes when output overruns, keeping a slow consumer from
  stalling a daemon.
- P0/P1 focused cases joined ctest and e2e now covers MCP default-deny;
  coverage artifact paths were fixed and the new cases run on the ASan leg.

## Documentation

Design documents, interface references and the application-development guide
live in the [Airymax documentation repository](https://atomgit.com/openairymax/docs),
under `AirymaxRT/`. Start with `AirymaxRT/README.md` for the full navigation,
`AirymaxRT/140-application-development/01-getting-started.md` for a five-minute
first run, and `AirymaxRT/30-interfaces/` for the API references.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) for the development workflow and coding
conventions. Run the test suite locally before opening a pull request; CI
enforces the same quality gates.

- Report bugs or request features: <https://atomgit.com/openairymax/agentrt/issues>
- Security vulnerabilities: see [SECURITY.md](SECURITY.md). Please do not file
  a public issue for anything exploitable.
- Support and questions: [SUPPORT.md](SUPPORT.md)

## License

Dual-licensed under **AGPL-3.0-or-later OR Apache-2.0**. You may choose either
licence; you are not obliged to comply with both, and you may not comply with
neither. Full text in [LICENSE](LICENSE).

| Your situation | Suggested licence | Why |
|----------------|-------------------|-----|
| Running a network service built on or modified from AgentRT | AGPL v3 | Its network-service clause requires publishing your modifications |
| Open-source derivative work | AGPL v3 | Copyleft keeps derivatives open |
| Embedding in a closed-source commercial product | Apache 2.0 | Permissive; proprietary derivatives allowed |
| Internal tooling | Apache 2.0 | No source-disclosure obligation |
| You need an explicit patent grant | Apache 2.0 | Contributors grant patents explicitly |
| Learning or research | Either | Both permit it |

The commercial memory provider under `products/memoryrovol` in the umbrella
project is distributed separately under a SPHARX Ltd. end-user licence and is
not covered by the dual licence above.

Copyright (c) 2025-2026 **SPHARX Ltd.** All Rights Reserved.
