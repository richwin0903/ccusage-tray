import SwiftUI
import Charts
import AppKit
import Combine

@main
struct CCUsageMenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let usage = UsageStore()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var usageSubscription: AnyCancellable?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var statusHealthTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        installStatusItem()

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 420, height: 500)
        popover.contentViewController = NSHostingController(
            rootView: UsagePopover(store: usage)
                .foregroundStyle(Color.primary)
                .background(Color(nsColor: .windowBackgroundColor))
                .frame(width: 420, height: 500)
        )

        usageSubscription = usage.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusItem() }
        }

        installRecoveryObservers()
        Task {
            await usage.refresh()
        }
    }

    private func installStatusItem() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.image = ClaudeIcon.image
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.toolTip = "CCUsage Tray"
        }
        updateStatusItem()
    }

    private func installRecoveryObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            let observer = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.recoverStatusItem() }
            }
            workspaceObservers.append(observer)
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.recoverStatusItem() }
        }

        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.statusItem?.button?.window == nil { self.recoverStatusItem() }
            }
        }
        statusHealthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func recoverStatusItem() {
        popover.performClose(nil)
        installStatusItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusHealthTimer?.invalidate()
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspaceCenter.removeObserver($0) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            Task { await usage.refresh() }
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        button.title = " " + usage.menuTitle
        statusItem?.length = NSStatusItem.variableLength
    }
}

struct UsagePopover: View {
    @ObservedObject var store: UsageStore
    @State private var hoveredDay: UsageDay?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("今日用量").font(.headline)
                    Text(store.lastUpdatedText)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.refresh(forceQuotaRefresh: true) }
                } label: {
                    Image(systemName: store.isLoading ? "arrow.trianglehead.2.clockwise.rotate.90" : "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(store.isLoading)
            }

            if let error = store.errorMessage {
                ContentUnavailableView("无法读取 ccusage", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                GeometryReader { geometry in
                    let cardWidth = (geometry.size.width - 16) / 3
                    HStack(spacing: 8) {
                        MetricCard(title: "今日费用", value: store.costText, tint: .green)
                            .frame(width: cardWidth)
                        MetricCard(title: "今日 Tokens", value: store.tokensText, tint: .blue)
                            .frame(width: cardWidth)
                        PeriodMetricCard(fiveHour: store.fiveHourCostText, sevenDays: store.sevenDayCostText)
                            .frame(width: cardWidth)
                    }
                }
                .frame(height: 78)

                if let notice = store.pricingWarningNotice {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .help(store.pricingStatus ?? notice)
                }

                if !store.modelWindows.isEmpty {
                    ModelWindowsSection(rows: store.modelWindows)
                        .layoutPriority(1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("最近 7 天每日消耗").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("悬停查看当日各模型")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    UsageChart(days: store.recentDays, hoveredDay: $hoveredDay)
                }

                if !store.compactQuotaItems.isEmpty {
                    CompactQuotaReferenceBar(items: store.compactQuotaItems, tooltip: store.quotaTooltipText)
                }
            }

            Spacer(minLength: 0)
            Divider()
            HStack {
                Button("退出") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                Spacer()
                Text(store.toolVersionText).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct CompactQuotaItem: Identifiable, Equatable {
    let id: String
    let label: String
    let summary: String
    let lowestPercent: Int
}

struct CompactQuotaReferenceBar: View {
    let items: [CompactQuotaItem]
    let tooltip: String

    private func color(for percent: Int) -> Color {
        if percent <= 15 { return .red }
        if percent <= 40 { return .orange }
        return .secondary
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("参考余量")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.quaternary)
                }
                HStack(spacing: 3) {
                    Text(item.label)
                        .foregroundStyle(.secondary)
                    Text(item.summary)
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(color(for: item.lowestPercent))
                }
                .font(.caption2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .help(tooltip)
    }
}

struct ModelWindowsSection: View {
    let rows: [ModelWindowRow]

    private static let colWidth: CGFloat = 56

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("模型消耗").font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("5h")
                    .frame(width: Self.colWidth, alignment: .trailing)
                Text("今日")
                    .frame(width: Self.colWidth, alignment: .trailing)
                Text("7d")
                    .frame(width: Self.colWidth + 6, alignment: .trailing)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)

            if rows.count <= 8 {
                rowsContent
            } else {
                ScrollView {
                    rowsContent
                }
                .frame(minHeight: 168)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
    }

    private var rowsContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows) { row in
                HStack(spacing: 6) {
                    Circle()
                        .fill(UsageStore.modelTint(for: row.modelName))
                        .frame(width: 6, height: 6)
                    Text(row.modelName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if row.isUnpriced {
                        Text("缺价格")
                            .foregroundStyle(.orange)
                            .frame(width: Self.colWidth * 3 + 18, alignment: .trailing)
                    } else {
                        costCell(row.fiveHourCost, width: Self.colWidth, highlight: row.fiveHourCost >= 0.005)
                        costCell(row.todayCost, width: Self.colWidth, highlight: row.todayCost >= 0.005)
                        costCell(row.sevenDayCost, width: Self.colWidth + 6, highlight: false)
                    }
                }
                .font(.caption)
            }
        }
    }

    private func costCell(_ value: Double, width: CGFloat, highlight: Bool) -> some View {
        Group {
            if value < 0.005 {
                Text("—")
                    .foregroundStyle(.tertiary)
            } else {
                Text(UsageStore.formatUSD(value))
                    .foregroundStyle(highlight ? .primary : .secondary)
                    .fontWeight(highlight ? .medium : .regular)
            }
        }
        .monospacedDigit()
        .frame(width: width, alignment: .trailing)
    }
}

struct UsageChart: View {
    let days: [UsageDay]
    @Binding var hoveredDay: UsageDay?

    private var yMaximum: Double {
        let largest = days.map(\.totalCost).max() ?? 0
        return largest > 0 ? largest * 1.18 : 1
    }

    var body: some View {
        Chart {
            ForEach(days) { day in
                BarMark(
                    x: .value("日期", day.shortDate),
                    y: .value("费用", day.totalCost),
                    width: .fixed(24)
                )
                    .foregroundStyle(barStyle(for: day))
                    .cornerRadius(3)
            }

            if let hoveredDay {
                RuleMark(x: .value("选中日期", hoveredDay.shortDate))
                    .foregroundStyle(Color.primary.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .annotation(position: .top, spacing: 6, overflowResolution: .init(x: .fit, y: .disabled)) {
                        HoverCard(day: hoveredDay)
                    }
            }
        }
        .chartYScale(domain: 0...yMaximum)
        .chartXAxis {
            AxisMarks(values: days.map(\.shortDate)) { _ in
                AxisValueLabel()
                    .foregroundStyle(Color.primary.opacity(0.78))
                AxisTick().foregroundStyle(Color(nsColor: .separatorColor))
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.14))
                AxisTick().foregroundStyle(Color(nsColor: .separatorColor))
                AxisValueLabel {
                    if let amount = value.as(Double.self) {
                        Text(String(format: "$%.0f", amount))
                            .foregroundStyle(Color.primary.opacity(0.78))
                    }
                }
            }
        }
        .chartPlotStyle { plot in
            plot
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.72))
                .border(Color(nsColor: .separatorColor), width: 1)
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        updateHover(phase, proxy: proxy, geometry: geometry)
                    }
            }
        }
        .frame(height: 92)
    }

    private func barStyle(for day: UsageDay) -> AnyShapeStyle {
        let isActive = hoveredDay == nil || hoveredDay?.id == day.id
        return AnyShapeStyle(isActive ? Color.blue.gradient : Color.blue.opacity(0.35).gradient)
    }

    private func updateHover(_ phase: HoverPhase, proxy: ChartProxy, geometry: GeometryProxy) {
        switch phase {
        case .active(let location):
            guard let plotFrame = proxy.plotFrame else { return }
            let plot = geometry[plotFrame]
            let x = location.x - plot.origin.x
            guard x >= 0, x <= plot.width,
                  let date: String = proxy.value(atX: x) else {
                hoveredDay = nil
                return
            }
            hoveredDay = days.first { $0.shortDate == date }
        case .ended:
            hoveredDay = nil
        }
    }
}

struct HoverCard: View {
    let day: UsageDay

    private var primaryModels: [ModelBreakdown] {
        let all = day.modelBreakdowns
            .filter { $0.cost > 0 || $0.totalTokens > 0 }
            .sorted {
                if abs($0.cost - $1.cost) > 1e-6 { return $0.cost > $1.cost }
                return $0.totalTokens > $1.totalTokens
            }
        guard day.totalCost > 0 else { return Array(all.prefix(3)) }
        let threshold = max(0.50, day.totalCost * 0.03)
        let major = all.filter { $0.cost >= threshold }
        return major.isEmpty ? Array(all.prefix(3)) : major
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(day.period).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(UsageStore.formatUSD(day.totalCost)).fontWeight(.semibold).monospacedDigit()
            }

            let models = primaryModels
            if !models.isEmpty {
                Divider().padding(.vertical, 2)
                ForEach(models) { model in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(UsageStore.modelTint(for: model.modelName))
                            .frame(width: 5, height: 5)
                        Text(model.modelName)
                            .lineLimit(1)
                        Spacer(minLength: 10)
                        Text(UsageStore.formatUSD(model.cost))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
                Divider().padding(.vertical, 2)
            }

            Text("\(UsageStore.compactTokens(day.totalTokens)) Tokens").foregroundStyle(.secondary)
        }
        .font(.caption)
        .frame(minWidth: 176, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .shadow(radius: 3)
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.bold()).monospacedDigit()
        }
        .frame(maxWidth: .infinity, minHeight: 62, maxHeight: 62, alignment: .leading)
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(tint.opacity(0.42), lineWidth: 1)
        }
    }
}

struct PeriodMetricCard: View {
    let fiveHour: String
    let sevenDays: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("本地周期").font(.caption).foregroundStyle(.secondary)
            periodRow("5h", value: fiveHour)
            periodRow("7d", value: sevenDays)
        }
        .frame(maxWidth: .infinity, minHeight: 62, maxHeight: 62, alignment: .leading)
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.42), lineWidth: 1)
        }
        .help("基于本机离线日志汇总近 5 小时与近 7 天的全模型等价消耗")
    }

    private func periodRow(_ label: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
        .font(.caption)
    }
}

struct ModelWindowRow: Identifiable, Equatable {
    var id: String { modelName }
    let modelName: String
    let fiveHourCost: Double
    let todayCost: Double
    let sevenDayCost: Double
    let isUnpriced: Bool
}

@MainActor
final class UsageStore: ObservableObject {
    @Published var days: [UsageDay] = []
    @Published var fiveHourByModel: [String: Double] = [:]
    @Published var quotaGroups: [QuotaGroupStatus] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var lastUpdated: Date?
    @Published var toolVersion: String?
    /// 本地和在线价目都尚未覆盖的模型；它们的费用没有计入总额。
    @Published var unpricedModels: Set<String> = []
    @Published var pricingStatus: String?

    var pricingWarningNotice: String? {
        if !unpricedModels.isEmpty {
            return "费用未完整：\(unpricedModels.count) 个模型待补价，稍后自动重试"
        }
        guard let status = pricingStatus,
              status.contains("失败") || status.contains("无效") || status.contains("未找到") || status.contains("无法应用") else {
            return nil
        }
        return status
    }

    var compactQuotaItems: [CompactQuotaItem] {
        quotaGroups.compactMap { group in
            let allFull = group.buckets.allSatisfy { $0.remainingPercent >= 100 }
            // 满额未使用的次要组（如 Antigravity 里的三方模型池）隐藏，保持底栏简洁。
            if group.id == "agy-3p" && allFull { return nil }
            let shortLabel: String
            switch group.id {
            case "agy-gemini": shortLabel = "AGY"
            case "agy-3p": shortLabel = "AGY·3P"
            case "codex": shortLabel = "Codex"
            default: shortLabel = group.title
            }
            let summary = group.buckets
                .map { "\($0.windowLabel) \($0.remainingPercent)%" }
                .joined(separator: "/")
            let lowest = group.buckets.map(\.remainingPercent).min() ?? 100
            return CompactQuotaItem(id: group.id, label: shortLabel, summary: summary, lowestPercent: lowest)
        }
    }

    var quotaTooltipText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM/dd HH:mm"
        var lines: [String] = []
        for group in quotaGroups {
            let parts = group.buckets.map { b -> String in
                if let resetAt = b.resetAt {
                    return "\(b.windowLabel) 剩余 \(b.remainingPercent)%（\(fmt.string(from: resetAt)) 重置）"
                }
                return "\(b.windowLabel) 剩余 \(b.remainingPercent)%"
            }
            lines.append("\(group.title)：" + parts.joined(separator: "，"))
        }
        lines.append("注：仅作参考；Claude 仅离线统计本地日志。")
        return lines.joined(separator: "\n")
    }

    static func formatUSD(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }

    nonisolated static func modelTint(for modelName: String) -> Color {
        let lower = modelName.lowercased()
        if lower.hasPrefix("claude") { return .orange }
        if lower.hasPrefix("gemini") { return .indigo }
        if lower.hasPrefix("gpt") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.hasPrefix("codex") {
            return .teal
        }
        return .secondary
    }

    /// ccusage 的价格来自 LiteLLM / models.dev，新模型上线后要等它们收录，
    /// 在那之前 ccusage 把该模型静默按 $0 计价（20.0.20 对 claude-fable-5-1 就是如此）。
    /// 这里放官方价目作为兜底，只在 ccusage 真算出 $0 时才通过 `--config` 覆盖回去，
    /// 上游补上价格后自动不再生效。价格取自各家官方价目表。
    nonisolated static let fallbackPricing: [String: ModelPrice] = [
        "claude-opus-5-5": ModelPrice(
            inputPerMillion: 4,
            outputPerMillion: 20,
            cacheWritePerMillion: 5,
            cacheReadPerMillion: 0.2
        ),
        "claude-fable-5-1": ModelPrice(
            inputPerMillion: 10,
            outputPerMillion: 50,
            cacheWritePerMillion: 12.5,
            cacheReadPerMillion: 0.25
        ),
        "claude-sonnet-5-5": ModelPrice(
            inputPerMillion: 3,
            outputPerMillion: 15,
            cacheWritePerMillion: 3.75,
            cacheReadPerMillion: 0.3
        ),
        "gemini-4-carbon": ModelPrice(
            inputPerMillion: 4,
            outputPerMillion: 20,
            cacheReadPerMillion: 0.2
        ),
        "gemini-4-argon": ModelPrice(
            inputPerMillion: 4,
            outputPerMillion: 20,
            cacheReadPerMillion: 0.2
        ),
        "gemini-4-neon": ModelPrice(
            inputPerMillion: 3,
            outputPerMillion: 15,
            cacheReadPerMillion: 0.15
        ),
        "gemini-4-hydrogen": ModelPrice(
            inputPerMillion: 1.5,
            outputPerMillion: 7.5,
            cacheReadPerMillion: 0.075
        ),
        // https://developers.openai.com/api/docs/models/gpt-6.1-sol （2026-10-09 核对）
        "gpt-6.1-sol": ModelPrice(
            inputPerMillion: 2,
            outputPerMillion: 10,
            cacheWritePerMillion: 2.5,
            cacheReadPerMillion: 0.1,
            fastMultiplier: 2
        ),
        "gpt-6-sol": ModelPrice(
            inputPerMillion: 2,
            outputPerMillion: 10,
            cacheWritePerMillion: 2.5,
            cacheReadPerMillion: 0.2,
            fastMultiplier: 2
        ),
        "gpt-6-luna": ModelPrice(
            inputPerMillion: 0.1,
            outputPerMillion: 0.5,
            cacheWritePerMillion: 0.125,
            cacheReadPerMillion: 0.01,
            fastMultiplier: 2
        ),
        // 长上下文（>272K input）那档 input 翻倍、output 1.5 倍，
        // ccusage 的覆盖只认 200K 的分档，这里按基础价算，长上下文会略少算。
        "gpt-6-astra": ModelPrice(
            inputPerMillion: 10,
            outputPerMillion: 50,
            cacheWritePerMillion: 12.5,
            cacheReadPerMillion: 1,
            fastMultiplier: 2
        ),
    ]

    private var timer: Timer?

    var toolVersionText: String { toolVersion.map { "ccusage \($0)" } ?? "ccusage" }

    init() {
        // 必须挂在 .common 模式：默认模式的定时器在事件跟踪期间会被挂起，
        // 面板开着、鼠标在上面动的时候就不再刷新，看到的数字是冻住的。
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    var today: UsageDay? {
        let key = Self.dateFormatter.string(from: Date())
        return days.first { $0.period == key }
    }

    var recentDays: [UsageDay] {
        var indexed: [String: UsageDay] = [:]
        for day in days { indexed[day.period] = day }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return (0..<7).compactMap { index in
            guard let date = calendar.date(byAdding: .day, value: index - 6, to: today) else { return nil }
            let period = Self.dateFormatter.string(from: date)
            return indexed[period] ?? UsageDay(
                period: period,
                totalTokens: 0,
                totalCost: 0,
                modelBreakdowns: [],
                agents: []
            )
        }
    }
    var todayModels: [ModelBreakdown] { today?.modelBreakdowns ?? [] }
    var modelWindows: [ModelWindowRow] {
        let todayKey = Self.localDayString(from: Date())
        let sevenDays = recentDays
        var sevenDayByModel: [String: Double] = [:]
        var sevenDayTokensByModel: [String: Int] = [:]
        var todayByModel: [String: Double] = [:]
        var seenModels = Set(fiveHourByModel.keys)

        for day in sevenDays {
            for item in day.modelBreakdowns where item.totalTokens > 0 || item.cost > 0 {
                seenModels.insert(item.modelName)
                sevenDayByModel[item.modelName, default: 0] += item.cost
                sevenDayTokensByModel[item.modelName, default: 0] += item.totalTokens
                if day.period == todayKey {
                    todayByModel[item.modelName, default: 0] += item.cost
                }
            }
        }

        let todayNames = Set(todayModels.map(\.modelName))
        let allRows = seenModels.map { name -> ModelWindowRow in
            let c5 = fiveHourByModel[name] ?? 0
            let cToday = todayByModel[name] ?? 0
            let c7 = sevenDayByModel[name] ?? 0
            let unpriced = unpricedModels.contains(name) && c5 == 0 && cToday == 0 && c7 == 0
            return ModelWindowRow(
                modelName: name,
                fiveHourCost: c5,
                todayCost: cToday,
                sevenDayCost: c7,
                isUnpriced: unpriced
            )
        }

        let sortedRows = allRows.sorted { a, b in
            let aActive = a.todayCost > 0 || a.fiveHourCost > 0 || (a.isUnpriced && todayNames.contains(a.modelName))
            let bActive = b.todayCost > 0 || b.fiveHourCost > 0 || (b.isUnpriced && todayNames.contains(b.modelName))
            if aActive != bActive { return aActive && !bActive }
            if abs(a.todayCost - b.todayCost) > 1e-6 { return a.todayCost > b.todayCost }
            if abs(a.fiveHourCost - b.fiveHourCost) > 1e-6 { return a.fiveHourCost > b.fiveHourCost }
            if abs(a.sevenDayCost - b.sevenDayCost) > 1e-6 { return a.sevenDayCost > b.sevenDayCost }
            return a.modelName < b.modelName
        }

        // 过滤长尾辅助模型（如后台自动审查、轻量子 Agent 或极低占比模型），只保留主力模型。
        let total7dCost = sortedRows.reduce(0) { $0 + $1.sevenDayCost }
        let totalTodayCost = sortedRows.reduce(0) { $0 + $1.todayCost }
        let total7dTokens = max(1, sevenDays.reduce(0) { $0 + $1.totalTokens })

        let majorRows = sortedRows.filter { row in
            if row.isUnpriced {
                let tokShare = Double(sevenDayTokensByModel[row.modelName] ?? 0) / Double(total7dTokens)
                return tokShare >= 0.03
            }
            let isMajor7d = total7dCost > 0 && row.sevenDayCost >= max(1.0, total7dCost * 0.03)
            let isMajorToday = totalTodayCost > 0 && row.todayCost >= max(1.0, totalTodayCost * 0.05)
            return isMajor7d || isMajorToday
        }

        return majorRows.isEmpty ? Array(sortedRows.prefix(3)) : majorRows
    }
    var menuTitle: String {
        let cost = today.map { String(format: "$%.2f", $0.totalCost) } ?? "$0.00"
        let missingToday = todayModels.contains { $0.cost == 0 && unpricedModels.contains($0.modelName) }
        return cost + (missingToday ? "+" : "")
    }
    var costText: String {
        today.map { String(format: "$%.2f", $0.totalCost) } ?? "$0.00"
    }
    var tokensText: String { Self.compactTokens(today?.totalTokens ?? 0) }
    var fiveHourCostText: String {
        let total = fiveHourByModel.values.reduce(0, +)
        return String(format: "$%.2f", total)
    }
    var sevenDayCostText: String {
        let cost = recentDays.reduce(0) { $0 + $1.totalCost }
        return String(format: "$%.2f", cost)
    }
    var lastUpdatedText: String {
        guard let lastUpdated else { return "等待刷新" }
        return "更新于 " + lastUpdated.formatted(date: .omitted, time: .shortened)
    }

    func refresh(forceQuotaRefresh: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let now = Date()
            let childEnv = Self.childEnvironment()
            let environment = try await ClaudeUsageCompatibility.shared.environment(childEnv)
            async let loadedReport = Self.loadDailyReport(extraArguments: [], environment: environment)
            async let loadedAntigravity = AntigravityUsage.shared.snapshot(now: now)
            async let loadedLocalFiveHour = RecentWindowUsage.shared.fiveHourTokens(now: now, environment: childEnv)
            async let instantQuotas = QuotaUsage.shared.instantSnapshot(now: now)

            var report = try await loadedReport
            let antigravitySnapshot = await loadedAntigravity
            let localFiveHourTokens = await loadedLocalFiveHour
            let initialQuotas = await instantQuotas
            if !initialQuotas.isEmpty {
                quotaGroups = initialQuotas
            }

            let includeAntigravity = !Self.reportIncludesAntigravity(report)

            // 先用官方内置价格与本地缓存；新模型再查在线价目，限时、限频并保存结果。
            let missing = Self.modelsMissingCost(in: report)
            var requestedModels = Set(missing.map { model in
                Self.fallbackPricing[model]?.isValid == true ? model : AntigravityUsage.pricingModelName(for: model)
            })
            for model in localFiveHourTokens.keys {
                let target = Self.fallbackPricing[model]?.isValid == true ? model : AntigravityUsage.pricingModelName(for: model)
                requestedModels.insert(target)
            }
            if includeAntigravity {
                requestedModels.formUnion(antigravitySnapshot.requiredPricingModels(builtIn: Self.fallbackPricing))
            }

            let resolution = await AutomaticPricing.shared.resolve(models: Array(requestedModels), builtIn: Self.fallbackPricing, now: now)
            let coveredPrices = Dictionary(uniqueKeysWithValues: missing.compactMap { model -> (String, ModelPrice)? in
                let canonical = AntigravityUsage.pricingModelName(for: model)
                guard let price = resolution.prices[model] ?? resolution.prices[canonical] else { return nil }
                let usages = report.daily.flatMap(\.modelBreakdowns).filter { $0.modelName == model }
                let supported = price.supports(
                    cacheWrite: usages.contains { ($0.cacheCreationTokens ?? 0) > 0 },
                    cacheRead: usages.contains { ($0.cacheReadTokens ?? 0) > 0 }
                )
                return supported ? (model, price) : nil
            })
            var priceStatus = resolution.status
            var confirmedFree: Set<String> = []
            if !coveredPrices.isEmpty {
                do {
                    if let config = try Self.writePricingConfig(prices: coveredPrices) {
                        let repriced = try await Self.loadDailyReport(extraArguments: ["--config", config.path], environment: environment)
                        // 显式配置不能丢掉用户原有覆盖，或因日志变化改动已计价统计。
                        // 不一致时保留原报告，下次刷新重新尝试。
                        guard Self.preservesKnownUsage(original: report, repriced: repriced, covered: Set(coveredPrices.keys)) else {
                            throw UsageError.command("自动补价统计与原报告不一致")
                        }
                        report = repriced
                        confirmedFree = Self.modelsWithFreeUsage(in: report, prices: coveredPrices)
                    }
                } catch {
                    // 补价失败也继续显示已经读取的 Token 与已知费用。
                    priceStatus = "价格暂时无法应用，稍后自动重试"
                }
            }

            var unresolved = Set(Self.modelsMissingCost(in: report)).subtracting(confirmedFree)
            var mergedFiveHour = Self.evaluateFiveHourCosts(
                tokensByModel: localFiveHourTokens,
                prices: resolution.prices,
                fallbackReport: report,
                unresolved: &unresolved
            )

            if includeAntigravity {
                let antigravitySummary = antigravitySnapshot.summarize(prices: resolution.prices)
                days = Self.mergeAntigravity(antigravitySummary.days, into: report.daily)
                for (model, cost) in antigravitySummary.fiveHourByModel {
                    mergedFiveHour[model, default: 0] += cost
                }
                unresolved.formUnion(antigravitySummary.unpricedModels)
            } else {
                days = report.daily.sorted { $0.period < $1.period }
            }

            fiveHourByModel = mergedFiveHour
            unpricedModels = unresolved
            pricingStatus = priceStatus
            errorMessage = nil
            lastUpdated = Date()

            // 异步刷新 Antigravity 官方额度（内置 10 分钟节流），不阻塞本地费用面板立即展示。
            Task { [weak self] in
                let refreshedQuotas = await QuotaUsage.shared.load(forceAgyRefresh: forceQuotaRefresh, now: now)
                await MainActor.run {
                    self?.quotaGroups = refreshedQuotas
                }
            }

            if toolVersion == nil,
               let raw = try? await Self.runCCUsage(arguments: ["--version"]),
               let text = String(data: raw, encoding: .utf8) {
                // 输出形如 "ccusage 20.0.20"，只取版本号
                toolVersion = text.split(separator: " ").last?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    nonisolated private static func localDayString(from date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    nonisolated private static func dailyArguments() -> [String] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let startDate = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let since = localDayString(from: startDate, calendar: calendar)
        return ["daily", "--json", "--offline", "--by-agent", "--timezone", TimeZone.current.identifier, "--since", since]
    }

    nonisolated private static func loadDailyReport(extraArguments: [String], environment: [String: String]) async throws -> UsageReport {
        let dailyData = try await runCCUsage(arguments: dailyArguments() + extraArguments, environment: environment)
        return try JSONDecoder().decode(UsageReport.self, from: dailyData)
    }

    nonisolated private static func evaluateFiveHourCosts(
        tokensByModel: [String: AntigravityTokenTotals],
        prices: [String: ModelPrice],
        fallbackReport: UsageReport,
        unresolved: inout Set<String>
    ) -> [String: Double] {
        var result: [String: Double] = [:]
        for (modelName, totals) in tokensByModel where totals.totalTokens > 0 {
            let canonical = AntigravityUsage.pricingModelName(for: modelName)
            if let price = prices[modelName] ?? prices[canonical],
               price.supports(cacheWrite: totals.cacheCreationTokens > 0, cacheRead: totals.cacheReadTokens > 0) {
                result[modelName] = Double(totals.inputTokens) * price.input
                    + Double(totals.outputTokens) * price.output
                    + Double(totals.cacheCreationTokens) * (price.cacheWrite ?? 0)
                    + Double(totals.cacheReadTokens) * (price.cacheRead ?? 0)
                continue
            }
            // 若该模型由 ccusage 自身离线库计价（不在 pricingOverrides 中），按当日/近期同模型的实际单价比例回退。
            let knownUsages = fallbackReport.daily.flatMap(\.modelBreakdowns).filter { $0.modelName == modelName && $0.cost > 0 && $0.totalTokens > 0 }
            let knownCost = knownUsages.reduce(0.0) { $0 + $1.cost }
            let knownTokens = knownUsages.reduce(0) { $0 + $1.totalTokens }
            if knownCost > 0 && knownTokens > 0 {
                result[modelName] = (knownCost / Double(knownTokens)) * Double(totals.totalTokens)
            } else {
                result[modelName] = 0
                unresolved.insert(modelName)
            }
        }
        return result
    }

    nonisolated private static func reportIncludesAntigravity(_ report: UsageReport) -> Bool {
        report.daily.contains { day in
            (day.agents ?? []).contains { $0.agent.caseInsensitiveCompare("antigravity") == .orderedSame }
        }
    }

    nonisolated private static func mergeAntigravity(_ antigravityDays: [AntigravityDayUsage], into ccusageDays: [UsageDay]) -> [UsageDay] {
        guard !antigravityDays.isEmpty else {
            return ccusageDays.sorted { $0.period < $1.period }
        }
        var indexed = Dictionary(ccusageDays.map { ($0.period, $0) }, uniquingKeysWith: { _, latest in latest })
        for agyDay in antigravityDays {
            if let existing = indexed[agyDay.period] {
                var modelsByName = Dictionary(existing.modelBreakdowns.map { ($0.modelName, $0) }, uniquingKeysWith: { _, latest in latest })
                for item in agyDay.models {
                    if let current = modelsByName[item.modelName] {
                        modelsByName[item.modelName] = ModelBreakdown(
                            modelName: item.modelName,
                            cost: current.cost + item.cost,
                            inputTokens: (current.inputTokens ?? 0) + item.tokens.inputTokens,
                            outputTokens: (current.outputTokens ?? 0) + item.tokens.outputTokens,
                            cacheCreationTokens: (current.cacheCreationTokens ?? 0) + item.tokens.cacheCreationTokens,
                            cacheReadTokens: (current.cacheReadTokens ?? 0) + item.tokens.cacheReadTokens
                        )
                    } else {
                        modelsByName[item.modelName] = ModelBreakdown(
                            modelName: item.modelName,
                            cost: item.cost,
                            inputTokens: item.tokens.inputTokens,
                            outputTokens: item.tokens.outputTokens,
                            cacheCreationTokens: item.tokens.cacheCreationTokens,
                            cacheReadTokens: item.tokens.cacheReadTokens
                        )
                    }
                }
                let mergedModels = modelsByName.values.sorted {
                    if $0.cost != $1.cost { return $0.cost > $1.cost }
                    if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
                    return $0.modelName < $1.modelName
                }
                var mergedAgents = existing.agents ?? []
                if agyDay.totalCost > 0 {
                    if let idx = mergedAgents.firstIndex(where: { $0.agent.caseInsensitiveCompare("antigravity") == .orderedSame }) {
                        mergedAgents[idx] = AgentBreakdown(agent: mergedAgents[idx].agent, totalCost: mergedAgents[idx].totalCost + agyDay.totalCost)
                    } else {
                        mergedAgents.append(AgentBreakdown(agent: "antigravity", totalCost: agyDay.totalCost))
                    }
                }
                indexed[agyDay.period] = UsageDay(
                    period: agyDay.period,
                    totalTokens: existing.totalTokens + agyDay.totalTokens,
                    totalCost: existing.totalCost + agyDay.totalCost,
                    modelBreakdowns: mergedModels,
                    agents: mergedAgents
                )
            } else {
                let models = agyDay.models.map { item in
                    ModelBreakdown(
                        modelName: item.modelName,
                        cost: item.cost,
                        inputTokens: item.tokens.inputTokens,
                        outputTokens: item.tokens.outputTokens,
                        cacheCreationTokens: item.tokens.cacheCreationTokens,
                        cacheReadTokens: item.tokens.cacheReadTokens
                    )
                }
                let agents = agyDay.totalCost > 0 ? [AgentBreakdown(agent: "antigravity", totalCost: agyDay.totalCost)] : []
                indexed[agyDay.period] = UsageDay(
                    period: agyDay.period,
                    totalTokens: agyDay.totalTokens,
                    totalCost: agyDay.totalCost,
                    modelBreakdowns: models,
                    agents: agents
                )
            }
        }
        return indexed.values.sorted { $0.period < $1.period }
    }

    /// 有 token 却算出 $0 的模型 —— ccusage 拿不到它的价格。
    nonisolated private static func modelsMissingCost(in report: UsageReport) -> [String] {
        var names: Set<String> = []
        for day in report.daily {
            for model in day.modelBreakdowns where model.cost == 0 && model.totalTokens > 0 {
                names.insert(model.modelName)
            }
        }
        return names.sorted()
    }

    /// 明确为免费的用量不属于漏价，避免缓存读取价格为零时反复报警。
    nonisolated private static func modelsWithFreeUsage(in report: UsageReport, prices: [String: ModelPrice]) -> Set<String> {
        var result = Set<String>()
        for (model, price) in prices {
            let usages = report.daily.flatMap(\.modelBreakdowns).filter { $0.modelName == model }
            guard !usages.isEmpty, usages.allSatisfy({ usage in
                (usage.inputTokens ?? 0) == 0 || price.input == 0
            }), usages.allSatisfy({ usage in
                (usage.outputTokens ?? 0) == 0 || price.output == 0
            }), usages.allSatisfy({ usage in
                (usage.cacheCreationTokens ?? 0) == 0 || price.cacheWrite == 0
            }), usages.allSatisfy({ usage in
                (usage.cacheReadTokens ?? 0) == 0 || price.cacheRead == 0
            }) else { continue }
            result.insert(model)
        }
        return result
    }

    nonisolated private static func preservesKnownUsage(original: UsageReport, repriced: UsageReport, covered: Set<String>) -> Bool {
        guard original.daily.count == repriced.daily.count else { return false }
        let indexed = Dictionary(repriced.daily.map { ($0.period, $0) }, uniquingKeysWith: { _, latest in latest })
        for day in original.daily {
            guard let newDay = indexed[day.period], day.totalTokens == newDay.totalTokens,
                  day.modelBreakdowns.count == newDay.modelBreakdowns.count else { return false }
            let models = Dictionary(newDay.modelBreakdowns.map { ($0.modelName, $0) }, uniquingKeysWith: { _, latest in latest })
            var addedCost = 0.0
            for model in day.modelBreakdowns {
                guard let newModel = models[model.modelName],
                      model.inputTokens == newModel.inputTokens,
                      model.outputTokens == newModel.outputTokens,
                      model.cacheCreationTokens == newModel.cacheCreationTokens,
                      model.cacheReadTokens == newModel.cacheReadTokens else { return false }
                if model.cost == 0, covered.contains(model.modelName) {
                    addedCost += newModel.cost - model.cost
                } else if abs(newModel.cost - model.cost) > 0.000_001 {
                    return false
                }
            }
            guard abs(newDay.totalCost - day.totalCost - addedCost) <= 0.000_001 else { return false }
        }
        return true
    }

    /// 只覆盖缺价模型，保持 ccusage 已经正常计算的模型不变。
    nonisolated private static func writePricingConfig(prices: [String: ModelPrice]) throws -> URL? {
        let overrides = prices.mapValues(\.overrides)
        guard !overrides.isEmpty else { return nil }

        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileWriteUnknown)
        }
        let directory = support.appendingPathComponent("CCUsageMenuBar", isDirectory: true)
        let url = directory.appendingPathComponent("ccusage-pricing.json")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = ["defaults": ["pricingOverrides": overrides]]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: url, options: .atomic)
        return url
    }

    /// ccusage 可执行文件的搜索顺序。
    ///
    /// 系统安装的版本优先于随 App 打包的那份 —— 打包副本是钉死的，
    /// 新模型上线后它会把新模型静默按 $0 计价（20.0.17 对 claude-opus-5 就是如此）。
    /// 打包副本仅作为「机器上没装 ccusage」时的兜底。
    nonisolated static func resolveBinary() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let override = ProcessInfo.processInfo.environment["CCUSAGE_BIN"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }

        let home = fm.homeDirectoryForCurrentUser
        candidates += [
            home.appendingPathComponent(".local/bin/ccusage"),
            URL(fileURLWithPath: "/opt/homebrew/bin/ccusage"),
            URL(fileURLWithPath: "/usr/local/bin/ccusage"),
            home.appendingPathComponent(".npm-global/bin/ccusage"),
            home.appendingPathComponent(".bun/bin/ccusage"),
            home.appendingPathComponent(".volta/bin/ccusage"),
        ]

        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/ccusage") {
            candidates.append(bundled)
        }

        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// GUI App 从 Finder 启动时 PATH 很小，`#!/usr/bin/env node` 这类
    /// shim 会找不到 node，所以这里补上常见的安装目录。
    nonisolated private static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = [
            "\(home)/.local/bin",
            "\(home)/.bun/bin",
            "\(home)/.volta/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        let existing = env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []
        var seen = Set<String>()
        env["PATH"] = (extra + existing).filter { seen.insert($0).inserted }.joined(separator: ":")
        return env
    }

    nonisolated private static func runCCUsage(arguments: [String], environment: [String: String]? = nil) async throws -> Data {
        guard let executable = resolveBinary() else {
            throw UsageError.command("找不到 ccusage 可执行文件。请先 `npm install -g ccusage`，或设置 CCUSAGE_BIN 环境变量指向它。")
        }
        let result = try await BoundedProcess.run(
            executable: executable,
            arguments: arguments,
            environment: environment ?? childEnvironment(),
            timeout: 20
        )
        guard result.status == 0 else {
            let message = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw UsageError.command((message?.isEmpty == false) ? message! : "ccusage 执行失败")
        }
        return result.stdout
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func compactTokens(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return "\(value)"
    }
}

struct UsageReport: Decodable { let daily: [UsageDay] }

struct UsageDay: Decodable, Identifiable {
    var id: String { period }
    let period: String
    let totalTokens: Int
    let totalCost: Double
    let modelBreakdowns: [ModelBreakdown]
    let agents: [AgentBreakdown]?
    var shortDate: String { String(period.suffix(5)) }

    /// 当天各 CLI（Claude / Codex ...）的花费，按金额从高到低。
    /// 需要 ccusage 带 `--by-agent` 才有值。
    var agentBreakdowns: [AgentBreakdown] {
        (agents ?? [])
            .filter { $0.totalCost > 0 }
            .sorted { $0.totalCost > $1.totalCost }
    }
}

struct ModelBreakdown: Decodable, Identifiable {
    var id: String { modelName }
    let modelName: String
    let cost: Double
    let inputTokens: Int?
    let outputTokens: Int?
    let cacheCreationTokens: Int?
    let cacheReadTokens: Int?

    var totalTokens: Int {
        (inputTokens ?? 0) + (outputTokens ?? 0) + (cacheCreationTokens ?? 0) + (cacheReadTokens ?? 0)
    }
}

struct AgentBreakdown: Decodable, Identifiable {
    var id: String { agent }
    let agent: String
    let totalCost: Double

    var displayName: String {
        switch agent.lowercased() {
        case "antigravity": return "Antigravity"
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "copilot": return "Copilot"
        case "gemini": return "Gemini"
        case "opencode": return "OpenCode"
        case "droid": return "Droid"
        case "amp": return "Amp"
        default: return agent.prefix(1).uppercased() + agent.dropFirst()
        }
    }

    var tint: Color {
        switch agent.lowercased() {
        case "antigravity": return .indigo
        case "claude": return .orange
        case "codex": return .teal
        case "copilot": return .purple
        case "gemini": return .blue
        default: return .gray
        }
    }
}

enum UsageError: LocalizedError {
    case command(String)
    var errorDescription: String? {
        switch self { case .command(let message): return message }
    }
}

@MainActor
enum ClaudeIcon {
    static let image: NSImage = {
        let url = Bundle.main.resourceURL?.appendingPathComponent("ClaudeSymbol.svg")
        let image = url.flatMap(NSImage.init(contentsOf:)) ?? NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Claude")!
        image.size = NSSize(width: 14, height: 14)
        image.isTemplate = true
        return image
    }()
}
