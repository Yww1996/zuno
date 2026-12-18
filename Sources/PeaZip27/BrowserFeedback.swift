import SwiftUI

struct FileNameLabel: View {
    let name: String
    let query: String

    static func match(_ query: String, in name: String) -> Range<String.Index>? {
        guard !query.isEmpty else { return nil }
        return name.range(of: query, options: .caseInsensitive, locale: .current)
    }

    var body: some View {
        Group {
            if let match = Self.match(query, in: name) {
                Text("\(name[..<match.lowerBound])\(Text(name[match]).bold().underline())\(name[match.upperBound...])")
            } else {
                Text(name)
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .accessibilityLabel(Text(name))
    }
}

struct ListFeedback: View {
    let loading: Bool
    let empty: Bool
    let archive: Bool
    @Binding var query: String
    @State private var showLoading = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if loading && showLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(archive ? "正在读取压缩包…" : "正在读取文件夹…")
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .transition(.opacity)
            } else if empty && !loading {
                VStack(spacing: 10) {
                    Image(systemName: query.isEmpty ? (archive ? "archivebox" : "folder") : "magnifyingglass")
                        .font(.system(size: 36)).foregroundStyle(.secondary)
                    Text(query.isEmpty ? "此处没有可显示的项目" : "未找到匹配的文件")
                        .font(.system(size: 13, weight: .semibold))
                    if !query.isEmpty {
                        Button("清除搜索") { query = "" }
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showLoading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: empty)
        .task(id: loading) {
            guard loading else { showLoading = false; return }
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { showLoading = true }
        }
    }
}

/// A fixed track keeps filenames and changing digits from shifting the bar.
/// Only the filled portion animates, never a whole list or a new job's reset.
struct TaskMeter: View {
    let value: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.accentColor)
                        .frame(width: geometry.size.width * max(0, min(1, value)))
                        .animation(reduceMotion ? nil : .linear(duration: 0.15), value: value)
                }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityLabel("任务进度")
        .accessibilityValue(Text(value.formatted(.percent.precision(.fractionLength(0)))))
    }
}

struct TaskPercent: View {
    let value: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(value.formatted(.percent.precision(.fractionLength(0))))
            .monospacedDigit()
            .contentTransition(reduceMotion ? .identity : .numericText(value: value * 100))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: value)
            .fixedSize()
    }
}
