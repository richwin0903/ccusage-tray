# CCUsage Tray

一个轻量、隐私友好的 Claude Code / Codex / Antigravity 用量查看器。在 macOS 顶部菜单栏或 Windows 任务栏托盘中快速查看今日费用，不必反复打开终端运行统计命令。

CCUsage Tray 基于 [ccusage](https://github.com/ccusage/ccusage) 构建桌面可视化外壳，并在 macOS 端直接读取 Antigravity 本地会话日志。它不会上传对话或用量数据，所有统计均在本机完成。

## 为什么做这个项目

ccusage 提供了非常完整的终端用量报告，但日常工作中，我们通常只想随时确认“今天用了多少钱”。本项目把这个最常用的信息放到系统菜单栏或托盘，同时保留最近七天趋势和 Token 明细。

## 运行效果

macOS 菜单栏直接显示今日费用：

![CCUsage Tray in the macOS menu bar](docs/images/macos-menubar.png)

点击后查看今日用量、最近七天趋势与模型费用：

<p align="center">
  <img src="docs/images/macos-dashboard.png" alt="CCUsage Tray dashboard on macOS" width="459">
</p>

## 功能

- macOS 原生菜单栏应用
- Windows 10/11 x64 系统托盘应用
- 今日费用、Token 数量、本地 5h / 7d 周期与最近七天按 Agent 拆分的趋势
- 每个模型独立的 `5h` / `今日` / `7d` 三窗口消耗明细，全部基于本机离线会话日志计算
- 零风控额度窗口：Codex 直接从本地会话日志读取 `rate_limits` 剩余比例与重置时间；Antigravity 低频调用官方 `agy usage --json` 查询 5h / 7d 剩余配额；Claude 全程仅离线读取本地日志，不读取凭据、不请求在线额度接口
- 支持 Claude Code、Codex、Gemini CLI 等 ccusage 覆盖的本地日志，以及 macOS 本机 Antigravity（IDE / CLI）会话日志
- 每 60 秒自动刷新
- 兼容 Claude Code 的 `usage.iterations[].model: null` 日志：仅在本机近期缓存副本中移除这个可选空字段，保留原始日志、Token 计数和去重信息；缓存随源日志增量更新并自动清理过期历史副本
- 仅在本机读取最近七天数据
- 内置 MIT 许可的 ccusage 原生程序，无需 Node.js
- 自动补价：缺失价格先使用内置官方价目和已保存价目，再限时查询 LiteLLM / models.dev 的同名模型；查到后自动重算并保存，断网时可继续使用缓存
- 查不到价格时，模型显示「缺价格」、总额标记「费用未完整」，今日菜单栏金额加 `+`；稍后自动重试

## macOS 构建

需要 macOS 14、Xcode 以及预先安装的 ccusage 20.0.20：

```bash
./build-app.sh
open build/CCUsage.app
```

当前构建脚本打包 Apple Silicon 版本。应用只出现在菜单栏，不显示 Dock 图标。

## 自动补价

正常刷新仍在本机离线统计。仅当本地用量出现未计价模型且内置价目不足时，才下载公开价目表；不会向价格源发送会话或用量数据。仅按 OpenAI / Anthropic / Google 原厂模型 ID 匹配（含 Antigravity 推理档位映射），不借用相近型号或转售商价格。模型实际使用的缓存 Token 必须也有价格，才会应用自动补价。

在线结果保存在 `~/Library/Application Support/CCUsageMenuBar/pricing-cache-v1.json`，包含价格来源和更新时间，重启后保留。请求有超时和重试间隔，源不可达时继续展示本地统计；上游开始正常计价后，不再覆盖该模型。

当前 ccusage 的长上下文覆盖固定在 200K，部分模型实际门槛为 272K。自动补价沿用标准基础档，不把 272K 价格错套到 200K；因此长上下文的估算仍可能偏低。

## 日志与补价回归检查

```bash
CCUSAGE_TEST_BIN="$(command -v ccusage)" ./Tests/run-claude-compatibility.sh
CCUSAGE_TEST_BIN="$(command -v ccusage)" ./Tests/run-automatic-pricing.sh
./Tests/run-antigravity-usage.sh
./Tests/run-window-and-quota.sh
```

检查日志兼容、价格解析、缓存持久化、断网与重试，以及合成用量的自动重算；不修改真实会话日志。

## Windows 构建

Windows 项目位于 `windows/`，需要 .NET 8 SDK 和
`@ccusage/ccusage-win32-x64` 原生程序。详细说明见 `windows/README.md`。

```bash
./windows/build-windows.sh
```

生成的自包含版本无需用户安装 .NET、Node.js 或 ccusage。

## 第三方组件

- [ccusage](https://github.com/ccusage/ccusage)：MIT License
- [Claude AI symbol](https://commons.wikimedia.org/wiki/File:Claude_AI_symbol.svg)：CC0 1.0；Claude 名称及标志可能受 Anthropic 商标权保护

本项目与 Anthropic 没有关联，也未获得 Anthropic 的认可或赞助。

## 致谢

特别感谢 [ryoppippi](https://github.com/ryoppippi) 和所有 ccusage 贡献者。他们完成了本地用量数据发现、模型价格计算以及多种 Coding Agent 的兼容工作；本项目的核心统计能力建立在这些开源成果之上。

也感谢 Swift、SwiftUI、.NET 和开源社区提供的跨平台开发工具。

欢迎提交 Issue、功能建议和 Pull Request。

## License

MIT
