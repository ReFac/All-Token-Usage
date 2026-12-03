import Charts
import SwiftUI
import UsageCore
import WidgetData

struct LiveOutputSpeedPanel: View {
    let model: UsageAppModel
    let provider: Provider?
    let origin: UsageOrigin
    let project: HistoryProjectKey?
    @State private var reading: LiveOutputSpeed?
    @State private var failed = false
    @State private var expanded: Set<ConversationKey> = []

    private struct Selection: Equatable {
        let provider: Provider?
        let origin: UsageOrigin
        let project: HistoryProjectKey?
        let interval: Int
        let switches: [String: HostCLISwitches]?
        let sourceOptions: [String: SourcePreference]?
        let remoteHosts: [RemoteHost]
    }

    private var l: AppLanguage { model.language }
    private var selectedOrigin: UsageOrigin { model.interface.outputSpeedOrigin ?? origin }
    private var selection: Selection {
        Selection(provider: provider, origin: selectedOrigin, project: project, interval: model.settings.liveSpeedInterval,
                  switches: model.settings.hostCLISwitches, sourceOptions: model.settings.sourceOptions,
                  remoteHosts: selectedOrigin == .local ? [] : model.settings.remoteHosts)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l.text("Live CLI output", "CLI 实时输出")).font(.headline)
                Spacer()
                Picker(l.text("Devices", "设备范围"), selection: Binding(
                    get: { selectedOrigin }, set: { model.interface.outputSpeedOrigin = $0 }
                )) {
                    ForEach(model.hostOptions(including: selectedOrigin), id: \.self) { host in
                        switch host {
                        case .all: Text(l.text("All devices", "所有设备")).tag(host)
                        case .local: Text(l.text("This Mac", "当前 Mac")).tag(host)
                        case .remote(let name): Text(name).tag(host)
                        }
                    }
                }.labelsHidden().fixedSize()
                Button(l.text("Update frequency", "更新频率"), systemImage: "gearshape") {
                    model.settingsHost = selectedOrigin
                    model.settingsPage = .checks
                    model.page = .settings
                }
            }
            Text(l.text("Shows reported output from running CLIs. All devices includes configured SSH hosts. Some CLIs report at the end of a turn.",
                        "按 CLI 已报告的输出计算。所有设备包含已配置的 SSH 主机。部分 CLI 会在一轮结束时报告。"))
                .font(.caption).foregroundStyle(.secondary)
            if failed {
                Text(l.text("Could not read recent CLI usage.", "无法读取近期 CLI 用量。")).foregroundStyle(.secondary)
            } else if let reading {
                if reading.sessions.isEmpty {
                    Text(l.text("Waiting for a CLI to report output…", "等待 CLI 报告输出…")).foregroundStyle(.secondary)
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(rate(reading.tokensPerSecond)).font(.title2.monospacedDigit().weight(.semibold))
                        Text(averageLabel(reading))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(reading.families) { family in
                        if family.hasChildren {
                            DisclosureGroup(isExpanded: Binding(
                                get: { expanded.contains(family.id) },
                                set: { open in
                                    if open { expanded.insert(family.id) } else { expanded.remove(family.id) }
                                }
                            )) {
                                ForEach(family.members) { member in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(member.conversationID == family.conversationID
                                                 ? l.text("Main conversation only", "主对话自身")
                                                 : (member.title ?? l.text("Untitled subconversation", "未命名子对话")))
                                                .lineLimit(2)
                                            if !member.models.isEmpty {
                                                Text(member.models.joined(separator: " · "))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                        Spacer(minLength: 8)
                                        Text(rate(member.tokensPerSecond)).monospacedDigit()
                                    }
                                    .font(.subheadline)
                                }
                            } label: { familyLabel(family) }
                        } else {
                            familyLabel(family)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .dashboardPanel()
        .task(id: selection) { await observe(selection) }
        .onDisappear { Task { await model.releaseLiveOutputCache() } }
    }

    private func familyLabel(_ family: LiveOutputSpeed.Family) -> some View {
        HStack(spacing: 8) {
            ProviderMark(provider: family.provider)
            VStack(alignment: .leading, spacing: 3) {
                Text(family.title ?? l.text("Untitled conversation", "未命名对话"))
                    .font(.subheadline.weight(.medium)).lineLimit(2)
                let models = family.models.count > 1 ? l.text("Multiple models", "多个模型") : family.models.first
                Text([family.provider.name, models, family.origin].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .help(family.models.joined(separator: " · "))
            }
            Spacer(minLength: 8)
            Text(rate(family.tokensPerSecond)).monospacedDigit()
        }
    }

    private func rate(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).locale(l.locale))
            + l.text(" tokens/s", " Token/秒")
    }

    private func averageLabel(_ reading: LiveOutputSpeed) -> String {
        let windows = reading.averagingWindows
        if windows.count > 1 {
            return l.text("Combined device rates", "各主机平均速度合计")
        }
        let seconds = windows.first ?? reading.windowSeconds
        return l.text("Average over the last \(seconds) s", "近 \(seconds) 秒平均")
    }

    private func observe(_ selection: Selection) async {
        reading = nil
        failed = false
        expanded.removeAll()
        var observer = LiveOutputSpeed.Observer()
        while !Task.isCancelled {
            var delay = selection.interval
            do {
                let inspection = try await model.liveOutputInspection(provider: selection.provider, origin: selection.origin)
                var rows = inspection.records
                try Task.checkCancellation()
                if let project = selection.project {
                    rows = rows.filter { $0.project == project.path && $0.origin == project.origin }
                }
                reading = observer.sample(rows, at: .now, interval: selection.interval,
                                          inventory: model.snapshot.conversationInventory,
                                          originIntervals: inspection.originIntervals, includesLocal: selection.origin.includes(nil))
                delay = inspection.checkInterval(local: selection.interval, for: selection.origin)
                if let reading { expanded.formIntersection(reading.families.map(\.id)) }
                failed = false
            } catch is CancellationError {
                return
            } catch {
                failed = true
            }
            try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(1))
        }
    }
}

struct LiveOutputSpeedPreferences: View {
    let model: UsageAppModel
    var host: UsageOrigin = .local
    @State private var minutes = ""

    private var override: Int? {
        if case .remote(let name) = host { return model.snapshot.remoteHostSettings[name]?.liveSpeedSeconds }
        return model.settings.liveSpeedSeconds
    }

    private var recommended: Int {
        if case .remote(let name) = host {
            return model.snapshot.remoteHostSettings[name]?.defaultLiveSpeedSeconds ?? HostPerformance.standardSpeedSeconds
        }
        return LiveOutputSpeed.defaultInterval
    }

    private var saved: Int { override ?? recommended }

    var body: some View {
        let l = model.language
        let interval = PollingInterval.parse(minutes: minutes).flatMap { LiveOutputSpeed.allowedIntervals.contains($0) ? $0 : nil }
        VStack(alignment: .leading, spacing: 8) {
            Text(l.text("Live CLI output updates", "CLI 实时输出更新")).font(.headline)
            HStack {
                TextField(l.text("Update interval", "更新间隔"), text: $minutes)
                    .monospacedDigit().frame(width: 125)
                Text(l.text("min", "分钟")).foregroundStyle(.secondary)
                Spacer()
                Button(l.text("Save interval", "保存频率")) { model.saveLiveSpeed(on: host, seconds: interval) }
                    .disabled(interval == nil || interval == saved || model.isRefreshing)
                Button(l.text("Use default", "恢复默认")) { model.saveLiveSpeed(on: host, seconds: nil) }
                    .disabled(override == nil || model.isRefreshing)
            }
            let defaultMinutes = PollingInterval.format(minutesFrom: recommended)
            Text(l.text("Enter 0.25–10 minutes. This host defaults to \(defaultMinutes) min.",
                        "可设为 0.25–10 分钟。本主机默认 \(defaultMinutes) 分钟。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .dashboardPanel()
        .onChange(of: saved, initial: true) { minutes = PollingInterval.format(minutesFrom: saved) }
    }
}

struct OutputTokenSpeedView: View {
    let speed: OutputTokenSpeed
    let language: AppLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let average = speed.average, let peak = speed.peak,
               let first = speed.latestHour.first, let last = speed.latestHour.last {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 22) {
                        metrics(average: average, peak: peak)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        metrics(average: average, peak: peak)
                    }
                }
                Text(language.text("Latest recorded hour", "最近有记录的一小时"))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Chart(speed.latestHour, id: \.start) { minute in
                    RectangleMark(
                        xStart: .value(language.text("Minute", "分钟"), minute.start),
                        xEnd: .value(language.text("Minute end", "分钟结束"), minute.start.addingTimeInterval(60)),
                        yStart: .value(language.text("Output tokens", "输出 Token"), 0.0),
                        yEnd: .value(language.text("Output tokens", "输出 Token"), minute.tokens)
                    )
                        .foregroundStyle(Color.clear)
                        .accessibilityLabel(minute.start.formatted(.dateTime.hour().minute().locale(language.locale)))
                        .accessibilityValue(minute.tokens.formatted(.number.locale(language.locale)))
                }
                .chartXScale(domain: first.start...last.start.addingTimeInterval(60))
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        if let anchor = proxy.plotFrame {
                            let plot = geometry[anchor]
                            Canvas { context, _ in
                                guard let bottom = proxy.position(forY: 0.0) else { return }
                                for minute in speed.latestHour where minute.tokens > 0 {
                                    guard let left = proxy.position(forX: minute.start),
                                          let right = proxy.position(forX: minute.start.addingTimeInterval(60)),
                                          let top = proxy.position(forY: minute.tokens) else { continue }
                                    let bar = Histogram.bar(left: left, right: right, top: top, bottom: bottom)
                                    context.fill(Histogram.outline(bar), with: .color(.teal))
                                }
                            }
                            .frame(width: plot.width, height: plot.height)
                            .position(x: plot.midX, y: plot.midY)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) {
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute().locale(language.locale))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        if let count = value.as(Double.self) {
                            AxisValueLabel { Text(TokenCountDisplay.compact(count)) }
                        }
                    }
                }
                .frame(height: 220)
                if speed.missingEvents > 0 {
                    Text(language.text("Some records have no timestamp or output count.",
                                       "部分记录缺少时间或输出数量。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(language.text("No timed output usage in this view.", "当前视图没有带时间的输出用量。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardPanel()
    }

    @ViewBuilder
    private func metrics(average: Double, peak: OutputTokenSpeed.Minute) -> some View {
        metric(language.text("Average per active minute", "活跃分钟平均"), average)
        if let hourPeak = speed.latestHourPeak ?? speed.latestHour.max(by: { $0.tokens < $1.tokens }) {
            metric(language.text("Latest hour peak", "该小时峰值"), hourPeak.tokens)
                .help(hourPeak.start.formatted(.dateTime.hour().minute().locale(language.locale)))
        }
        metric(language.text("Selected range peak", "范围内峰值"), peak.tokens)
    }

    private func metric(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(TokenCountDisplay.compact(value) + " " + language.text("tokens/min", "Token/分钟"))
                .font(.title3.monospacedDigit().weight(.semibold))
                .fixedSize()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }
}
