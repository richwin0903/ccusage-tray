# CCUsage Tray

一个轻量、隐私友好的本地 Coding Agent 用量看板，支持 **Claude Code、Codex、Antigravity 与 Gemini CLI**。在 macOS 顶部菜单栏或 Windows 系统托盘中实时查看今日等价消耗，不必反复打开终端运行统计命令。

CCUsage Tray 基于 [ccusage](https://github.com/ccusage/ccusage) 与原生本地日志解析构建。它不会上传任何对话记录、账号凭据或用量数据，所有会话统计均在本机离线完成。

## 运行效果

macOS 顶部菜单栏实时显示今日累计费用：

![CCUsage Tray in the macOS menu bar](docs/images/menubar-v05.png)

点击图标展开面板，查看今日概览、各主力模型的 `5h / 今日 / 7d` 消耗对比、最近 7 天每日趋势与参考配额余量：

<p align="center">
  <img src="docs/images/dashboard-v05.png" alt="CCUsage Tray dashboard on macOS" width="440">
</p>

## 功能特性

- **多工具本地汇总**：支持 Claude Code、Codex、Gemini CLI 等 `ccusage` 覆盖的本地日志，并在 macOS 端原生增量解析 Antigravity（IDE 与 CLI）的会话日志。
- **主力模型三窗口看板**：按模型并列展示 **`5h`（近 5 小时滚动） / `今日` / `7d`（近 7 天累计）** 三列等价费用，自动过滤后台审查与轻量子 Agent 等极低占比长尾项，聚焦主力模型水位。
- **近 7 天每日模型明细**：柱状图展示最近七天每日消耗趋势，鼠标悬停任意日期即可查看当日各主力模型的花费拆分与总 Token 数。
- **零风控参考余量**：
  - **Claude**：100% 纯离线读取本机 `.jsonl` 日志，不读取 Keychain / OAuth 凭据，不向官方或第三方发送任何账号查询请求。
  - **Codex**：纯离线读取本机 `~/.codex/sessions` 日志中已记录的 `rate_limits` 剩余比例与重置时间（自动排除自定义第三方网关会话）。
  - **Antigravity**：通过官方 CLI `agy usage --json` 低频（10 分钟节流缓存）读取 `5h / 7d` 剩余配额百分比。
- **公开目录自动补价**：新模型尚未被上游离线表收录时，先匹配内置官方基准价与本地缓存，再限时匿名查询 LiteLLM / `models.dev` 中的 OpenAI / Anthropic / Google 原厂模型单价（含 Antigravity 推理档位自动归一）；仍无价格的模型在列表中明确标记「缺价格」、菜单栏金额加 `+`。
- **Claude 日志增量兼容**：针对 `ccusage` 拒收 `usage.iterations[].model: null` 的情况，仅在本机近期缓存镜像中剥离该空字段并自动淘汰超过 9 天的陈旧副本，绝不修改原始会话文件。
- **原生常驻体验**：macOS 14+ 原生 SwiftUI 菜单栏应用（无 Dock 图标，每 60 秒及点开面板时自动刷新，支持睡眠唤醒恢复与外部子进程超时保护）；同时提供 Windows 10/11 x64 轻量托盘版本。

## macOS 构建与运行

需要 macOS 14 或更高版本、Xcode（或 Command Line Tools，Swift 6.0）以及本机已安装的 `ccusage`（例如 `npm install -g ccusage`）：

```bash
./build-app.sh
open build/CCUsage.app
```

若希望构建出自带 `ccusage` 原生可执行文件的独立分发包，可在打包时传入二进制与许可证路径：

```bash
CCUSAGE_BIN=/path/to/ccusage CCUSAGE_LICENSE=/path/to/LICENSE ./build-app.sh
```

## 自动补价与计费说明

面板展示的金额是基于本地 Token 记录折算的**等价公开 API 费用**，便于衡量不同订阅工具与各模型在 5 小时和 7 天窗口内的消耗强度。

正常刷新全程离线运行。仅当本地日志出现未计价模型且内置价目表未覆盖时，才使用无 Cookie 的临时会话下载公开价目表 JSON，不会向价格源发送模型名称或用量数据。在线结果缓存在 `~/Library/Application Support/CCUsageMenuBar/pricing-cache-v1.json`，断网时继续使用上次有效缓存；模型实际使用到的缓存 Token 类别必须同样具备明确单价才会应用补价。

当前长上下文阶梯（如 >200K 或 >272K 上下文涨价）统一按基础标准档估算，超长会话的实际等价费用可能高于面板数值。

## 回归测试

仓库包含 4 套无副作用回归检查（均在临时沙盒目录内运行，不触碰真实会话日志）：

```bash
CCUSAGE_TEST_BIN="$(command -v ccusage)" ./Tests/run-claude-compatibility.sh
CCUSAGE_TEST_BIN="$(command -v ccusage)" ./Tests/run-automatic-pricing.sh
./Tests/run-antigravity-usage.sh
./Tests/run-window-and-quota.sh
```

覆盖 Claude 空字段兼容与过期副本清理、OpenAI / Anthropic / Google 公开价目解析与缓存退避、Antigravity 档位映射与增量快照、以及 `5h` 本地窗口去重与零风控余量解析。

## Windows 构建

Windows 托盘版位于 `windows/`，展示今日费用、Tokens 与近 7 天趋势，需要 .NET 8 SDK 与 `@ccusage/ccusage-win32-x64`（详见 `windows/README.md`）：

```bash
./windows/build-windows.sh
```

## 贡献者与致谢

- **贡献者**：[@richwin0903](https://github.com/richwin0903)、**Claude**（Claude Code）、**GPT**（OpenAI Codex）与 **Gemini**（Google Antigravity）联合设计与开发。
- **第三方组件**：
  - [ccusage](https://github.com/ccusage/ccusage)：MIT License。特别感谢 [ryoppippi](https://github.com/ryoppippi) 及所有贡献者在多 Coding Agent 本地日志解析与计价上的开源工作。
  - [Claude AI symbol](https://commons.wikimedia.org/wiki/File:Claude_AI_symbol.svg)：CC0 1.0；Claude 名称及标志受 Anthropic 商标权保护。本项目与 Anthropic、OpenAI 或 Google 无关联。

欢迎提交 Issue 与 Pull Request。

## License

MIT
