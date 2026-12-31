# 安全策略

## 报告漏洞

请将漏洞报告发送至 `security@spharx.cn`，勿在公开 Issue 中披露细节。

报告请尽量包含：受影响版本、复现步骤、影响范围与已知的修复建议。

我们会在收到报告后通过邮件确认，并在评估后与你协调修复与披露时间。
本文件不承诺固定的响应时限或修复期限，也不提供加密邮箱或 PGP 密钥。

## 支持范围

本项目处于 0.1.x 预发布阶段，仅对当前主线（`main` 分支）的最新版本
提供安全修复；旧版本请先升级到最新版本再验证问题是否仍然存在。

## 本仓库与子模块

本仓库是运行时的发布聚合仓，实际代码位于 `atoms`、`commons`、`daemons`、
`gateway`、`heapstore`、`protocols` 等子模块，以及同级的 `sdk/` 与
`products/` 仓库。安全修复会先在对应组件仓落地，再通过子模块指针推进到
本仓库的发布版本。

## 相关文档

- [CONTRIBUTING.md](CONTRIBUTING.md)
- [Releases](https://github.com/openairymax/agentrt/releases)
