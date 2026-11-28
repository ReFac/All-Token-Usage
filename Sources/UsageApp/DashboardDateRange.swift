import SwiftUI
import UsageCore

struct DashboardDateRangeSheet: View {
    let language: AppLanguage
    let apply: (DateInterval) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var start: Date
    @State private var end: Date

    init(range: DateInterval?, language: AppLanguage, apply: @escaping (DateInterval) -> Void) {
        self.language = language
        self.apply = apply
        let today = Calendar.current.dateInterval(of: .day, for: Date())
        _start = State(initialValue: range?.start ?? today?.start ?? Date())
        _end = State(initialValue: range?.end ?? today?.end ?? Date().addingTimeInterval(86_400))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(language.text("Custom date range", "自定义日期范围")).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(language.text("From", "起始时间"))
                    DatePicker(language.text("Start date and time", "起始日期与时间"), selection: $start, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
                GridRow {
                    Text(language.text("Until", "截止时间"))
                    DatePicker(language.text("End date and time", "截止日期与时间"), selection: $end, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
            }
            if end <= start {
                Text(language.text("Choose an end time after the start time.", "截止时间必须晚于起始时间。"))
                    .font(.caption).foregroundStyle(.red)
            } else {
                Text(language.text("Includes records at the start time and before the end time.", "包含起始时间及之后、截止时间之前的记录。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(language.text("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Apply range", "应用范围")) {
                    guard end > start else { return }
                    apply(DateInterval(start: start, end: end))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(end <= start)
            }
        }
        .padding(22)
        .frame(width: 450)
    }
}
