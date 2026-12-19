import SwiftUI

/// This screen has no network or persistence dependency. Only returning
/// to the separate composer and pressing Send can submit the photo.
struct ChartReview: View {
    @Environment(\.dismiss) private var dismiss
    let jpeg: Data
    @State private var result: ChartReading?
    @State private var problem: String?
    @State private var left = 0
    @State private var right = 1

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let preview = UIImage(data: jpeg) {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 208)
                            .frame(maxWidth: .infinity).accessibilityLabel("核对用原图预览")
                    }
                } footer: {
                    Text("只在本机识别，不上传、不记账。小数点或遮挡可能影响识别，请对照原图。")
                }
                if let result {
                    Section {
                        ForEach(result.columns) { column in
                            let label = column.checkName ? column.name + "（请核对类别）" : column.name
                            LabeledContent(label) {
                                Text(column.amount)
                                    .foregroundStyle(column.fen == nil ? Color.secondary : Color.primary)
                                    .monospacedDigit()
                            }.accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(label)，\(column.amount)")
                        }
                        Text(result.summary).font(.callout)
                    } header: { Text("按图中顺序") }
                    Section {
                        Text(result.compare(left, right)).font(.callout.weight(.medium))
                            .accessibilityIdentifier("chartDifference")
                        selector("类别一", choice: $left, result: result)
                        selector("类别二", choice: $right, result: result)
                            .accessibilityIdentifier("chartRightCategory")
                    } header: { Text("比较金额") }
                } else if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.callout)
                } else {
                    ProgressView("正在本机识别…")
                }
            }
            .navigationTitle("核对柱状图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("返回预览") { dismiss() }.accessibilityIdentifier("closeChart")
                }
            }
        }
        .task {
            do {
                let reading = try await PicturePipeline.shared.readChart(jpeg)
                guard !Task.isCancelled else { return }
                result = reading
            } catch {
                guard !Task.isCancelled else { return }
                problem = (error as? ChartProblem)?.errorDescription ?? "没能核对这张图，请返回预览换一张。"
            }
        }
    }

    private func selector(_ title: String, choice: Binding<Int>, result: ChartReading) -> some View {
        Picker(title, selection: choice) {
            ForEach(result.columns.indices, id: \.self) { index in
                Text(result.columns[index].name).tag(index)
            }
        }
    }
}
