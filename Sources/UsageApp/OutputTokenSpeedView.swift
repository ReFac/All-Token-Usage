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

    private struct Selection: Equatable {
        let provider: Provider?
        let origin: UsageOrigin
        let project: HistoryProjectKey?
        let interval: Int
        let switches: [String: HostCLISwitches]?
        let sourceOptions: [String: SourcePreference]?
    }

    private var l: AppLanguage { model.language }
    private var selection: Selection {
        Selection(provider: provider, origin: origin, project: project, interval: model.settings.liveSpeedInterval,
                  switches: model.settings.hostCLISwitches, sourceOptions: model.settings.sourceOptions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l.text("Live CLI output", "CLI 实时输出")).font(.headline)
                Spacer()
                Button(l.text("Update frequency", "更新频率"), systemImage: "gearshape") {
                    model.settingsHost = .local
                    model.settingsPage = .checks
                    model.page = .settings
                }
            }
            Text(l.text("Shows output reported by current sessions. Some CLIs report tokens at the end of a turn. SSH sessions update with their usage sync.",
                        "按当前会话实际报告的 Token 计算。部分 CLI 会在一轮结束时报告，SSH 会话随远程用量同步更新。"))
                .font(.caption).foregroundStyle(.secondary)
            if failed {
                Text(l.text("Could not read recent CLI usage.", "无法读取近期 CLI 用量。")).foregroundStyle(.secondary)
            } else if let reading {
                if reading.sessions.isEmpty {
                    Text(l.text("Waiting for a CLI to report output…", "等待 CLI 报告输出…")).foregroundStyle(.secondary)
                } else {
                    let seconds = reading.windowSeconds
                    HStack(alignment: .firstTextBaseline) {
                        Text(rate(reading.tokensPerSecond)).font(.title2.monospacedDigit().weight(.semibold))
                        Text(l.text("Average over the last \(seconds) s", "近 \(seconds) 秒平均"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(reading.sessions.prefix(12)) { session in
                        HStack(spacing: 8) {
                            ProviderMark(provider: session.provider)
                            VStack(alignment: .leading, spacing: 3) {
                                Text([session.provider.name, session.model].compactMap { $0 }.joined(separator: " · "))
                                    .font(.subheadline.weight(.medium))
                                Text([session.title ?? session.conversationID, session.origin].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(rate(session.output / Double(seconds))).monospacedDigit()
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

    private func rate(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).locale(l.locale))
            + l.text(" tokens/s", " Token/秒")
    }

    private func observe(_ selection: Selection) async {
        reading = nil
        failed = false
        var observer = LiveOutputSpeed.Observer()
        while !Task.isCancelled {
            do {
                var rows = try await model.liveOutputRecords(provider: selection.provider, origin: selection.origin)
                try Task.checkCancellation()
                if let project = selection.project {
                    rows = rows.filter { $0.project == project.path && $0.origin == project.origin }
                }
                reading = observer.sample(rows, at: .now, interval: selection.interval)
                failed = false
            } catch is CancellationError {
                return
            } catch {
                failed = true
            }
            try? await Task.sleep(for: .seconds(selection.interval), tolerance: .seconds(1))
        }
    }
}

struct LiveOutputSpeedPreferences: View {
    let model: UsageAppModel
    @State private var minutes = ""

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
                Button(l.text("Save interval", "保存频率")) {
                    if let interval { model.modifySettings { $0.liveSpeedSeconds = interval } }
                }
                .disabled(interval == nil || interval == model.settings.liveSpeedInterval)
            }
            Text(l.text("Enter 0.25–1 minute. Runs while the Output token speed page is open.",
                        "可设为 0.25–1 分钟。在「输出 Token 速度」页面打开时更新。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .dashboardPanel()
        .onAppear { minutes = PollingInterval.format(minutesFrom: model.settings.liveSpeedInterval) }
        .onChange(of: model.settings.liveSpeedInterval) {
            minutes = PollingInterval.format(minutesFrom: model.settings.liveSpeedInterval)
        }
    }
}

struct OutputTokenSpeedView: View {
    let speed: OutputTokenSpeed
    let language: AppLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let average = speed.average, let peak = speed.peak {
                HStack(spacing: 22) {
                    metric(language.text("Average per active minute", "活跃分钟平均"), average)
                    metric(language.text("Peak minute", "峰值分钟"), peak.tokens)
                }
                Text(language.text("Latest recorded hour", "最近有记录的一小时"))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Chart(speed.latestHour, id: \.start) { minute in
                    BarMark(x: .value(language.text("Minute", "分钟"), minute.start, unit: .minute),
                            y: .value(language.text("Output tokens", "输出 Token"), minute.tokens))
                        .foregroundStyle(Color.teal)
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

    private func metric(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(TokenCountDisplay.compact(value) + " " + language.text("tokens/min", "Token/分钟"))
                .font(.title3.monospacedDigit().weight(.semibold))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }
}
