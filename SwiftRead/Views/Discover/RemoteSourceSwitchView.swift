import SwiftUI
import SwiftData

/// 远程书籍换源：选书源 → 搜索 → 比较 → 确认 → 完成。
struct RemoteSourceSwitchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings

    let book: Book
    private let missingLink: Bool
    @StateObject private var vm: RemoteSourceSwitchViewModel

    @State private var showChapterPicker = false
    @State private var readingBook: Book?
    @State private var confirmFuzzy = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    init(book: Book) {
        self.book = book
        let link = book.remoteLink
        self.missingLink = (link == nil)
        let resolved = link ?? RemoteBookLink(sourceID: UUID(),
                                              sourceURL: "",
                                              sourceName: book.publisher,
                                              bookURL: book.identifier,
                                              bookName: book.title,
                                              author: book.author)
        _vm = StateObject(wrappedValue: RemoteSourceSwitchViewModel(book: book, link: resolved))
    }

    var body: some View {
        NavigationStack {
            Group {
                if missingLink {
                    missingLinkState
                } else {
                    switch vm.step {
                    case .source: sourceStep
                    case .search: searchStep
                    case .compare: compareStep
                    case .done: doneStep
                    }
                }
            }
            .navigationTitle("更换书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .sheet(isPresented: $showChapterPicker) {
                if let plan = vm.plan {
                    ChapterPickerView(titles: plan.targetChapters.map(\.name),
                                      selectedIndex: plan.match.targetIndex) { index in
                        vm.selectChapter(index: index, reason: "用户手动选择章节")
                        showChapterPicker = false
                    }
                }
            }
            .fullScreenCover(item: $readingBook) { target in
                ReaderLauncher(book: target)
                    .environmentObject(appSettings)
            }
            .alert("使用模糊匹配结果？", isPresented: $confirmFuzzy) {
                Button("确认使用") { commit() }
                Button("取消", role: .cancel) {}
            } message: {
                let match = vm.plan?.match
                Text("目标章节为「\(match?.targetTitle ?? "")」，匹配方式为「\(match?.kind.label ?? "")」，"
                     + "可信度 \(Int(((match?.confidence ?? 0) * 100).rounded()))%。请确认这是同一章。")
            }
            .onDisappear { vm.cancelAll() }
        }
        .tint(accent)
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("关闭") {
                vm.cancelAll()
                dismiss()
            }
        }
        if vm.step == .search || vm.step == .compare {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    vm.backToSources()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("重新选择书源")
            }
        }
    }

    // MARK: - 步骤一：选书源

    private var sourceStep: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(vm.origin.bookTitle)
                            .font(.system(size: 15, weight: .medium))
                            .lineLimit(2)
                        if vm.currentSourceMissing {
                            Text("书源已删除")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                        }
                    }
                    Text("当前来源：\(vm.currentSourceName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("已读至：\(vm.origin.chapterTitle)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 4)
            } header: {
                Text("要换源的书")
            }

            if vm.sources.isEmpty {
                Section {
                    VStack(spacing: 9) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(accent)
                        Text("没有可用的目标书源")
                            .font(.system(size: 15, weight: .medium))
                        Text("换源需要「已启用、文本书源、配置了搜索规则、且不是当前来源」的书源。请先在设置里导入或启用其他书源。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                }
            } else {
                Section {
                    ForEach(vm.sources) { source in
                        Button {
                            vm.select(source: source)
                        } label: {
                            HStack(spacing: 11) {
                                Image(systemName: "book.pages")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(accent)
                                    .frame(width: 28, height: 28)
                                    .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(source.name)
                                        .font(.system(size: 15))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(source.sourceURL)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("选择目标书源")
                        Spacer()
                        Text("\(vm.sources.count) 个")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("只列出已启用、有搜索规则、且与当前来源不同的书源。")
                        .font(.system(size: 11))
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - 步骤二：搜索

    private var searchStep: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("书名或作者", text: $vm.keyword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { vm.search() }
                    if !vm.keyword.isEmpty {
                        Button {
                            vm.keyword = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 10) {
                    Button {
                        vm.search()
                    } label: {
                        Label("搜索", systemImage: "magnifyingglass")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.searchPhase == .searching
                              || vm.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if vm.searchPhase == .searching {
                        Button("取消") { vm.cancelSearch() }
                            .font(.system(size: 13))
                            .foregroundStyle(accent)
                        ProgressView().controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    Text(vm.selectedSource?.name ?? "")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let error = vm.errorMessage {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                }

                if vm.searchPhase == .finished && vm.hits.isEmpty && vm.errorMessage == nil {
                    Text("没有搜到相关书籍。可以修改关键词再试，或换一个书源。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                if vm.searchPhase == .cancelled {
                    Text("搜索已取消。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("在「\(vm.selectedSource?.name ?? "")」中搜索")
            } footer: {
                Text("换源不会自动认定同名书是同一本，请确认候选结果。")
                    .font(.system(size: 11))
            }

            if !vm.hits.isEmpty {
                Section("搜索结果") {
                    ForEach(vm.hits) { hit in
                        Button {
                            vm.choose(hit)
                        } label: {
                            hitRow(hit)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func hitRow(_ hit: RemoteSearchHit) -> some View {
        HStack(alignment: .top, spacing: 11) {
            RemoteCoverView(urlString: hit.book.coverURL, compact: true,
                            sourceID: hit.sourceID,
                            referer: hit.book.bookURL.isEmpty ? hit.sourceURL : hit.book.bookURL)
                .frame(width: 52, height: 74)
            VStack(alignment: .leading, spacing: 4) {
                Text(hit.book.name)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(hit.book.displayAuthor)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !hit.book.intro.isEmpty {
                    Text(hit.book.intro)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    // MARK: - 步骤三：比较

    private var compareStep: some View {
        List {
            if vm.isPreparing {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在获取目标详情与目录…")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("取消") { vm.cancelPreparation() }
                            .font(.system(size: 12))
                    }
                }
            } else if let plan = vm.plan {
                Section("原书") {
                    labeled("书名", vm.origin.bookTitle)
                    labeled("作者", vm.origin.author.isEmpty ? "未知作者" : vm.origin.author)
                    labeled("书源", vm.currentSourceName)
                    labeled("书籍地址", displayURL(vm.origin.bookURL))
                    labeled("目录", vm.origin.chapterCount > 0 ? "\(vm.origin.chapterCount) 章" : "未知")
                    labeled("当前章节", vm.origin.chapterTitle)
                }

                Section("目标书") {
                    labeled("书名", plan.targetBook.name)
                    labeled("作者", plan.targetBook.displayAuthor)
                    labeled("书源", plan.targetSourceName)
                    labeled("书籍地址", displayURL(plan.targetBook.bookURL))
                    labeled("目录", "\(plan.targetChapterCount) 章")
                }

                Section {
                    if let index = plan.match.targetIndex, plan.targetChapters.indices.contains(index) {
                        labeled("原章节", vm.origin.chapterTitle)
                        labeled("目标章节", chapterLine(index: index, title: plan.targetChapters[index].name))
                    } else {
                        labeled("原章节", vm.origin.chapterTitle)
                        labeled("目标章节", "未确定")
                    }
                    HStack(alignment: .top) {
                        Text("匹配方式")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 72, alignment: .leading)
                        Text(matchLabel(plan.match))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(matchColor(plan.match.kind))
                        Spacer(minLength: 0)
                    }
                    Text(plan.match.reason)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text(offsetText(plan))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } header: {
                    Text("章节匹配")
                } footer: {
                    if plan.match.kind.needsConfirmation {
                        Text("该结果不是确定匹配，确认前请核对章节名。换源后如果发现章节不对，可以再次换源或手动选择章节。")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    } else {
                        Text("换源只替换来源与章节位置，书名、作者、封面、加入时间、阅读设置都保持不变。")
                            .font(.system(size: 11))
                    }
                }

                if plan.match.targetIndex == nil || plan.match.kind == .manual {
                    Section {
                        Button {
                            showChapterPicker = true
                        } label: {
                            Label("手动选择章节", systemImage: "list.bullet")
                        }
                        Button {
                            vm.restartFromFirstChapter()
                        } label: {
                            Label("从第一章开始", systemImage: "arrow.uturn.backward")
                        }
                    }
                } else if plan.match.kind.needsConfirmation {
                    Section {
                        Button {
                            showChapterPicker = true
                        } label: {
                            Label("改为手动选择章节", systemImage: "list.bullet")
                        }
                    }
                }

                Section {
                    Button {
                        if vm.plan?.match.kind == .fuzzy {
                            confirmFuzzy = true
                        } else {
                            commit()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.isCommitting {
                                ProgressView().controlSize(.small)
                                Text("正在换源…")
                            } else {
                                Text("确认换源")
                                    .font(.system(size: 15, weight: .semibold))
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!vm.canConfirm)

                    if let error = vm.errorMessage {
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                Section {
                    Text("准备换源数据失败。")
                        .font(.system(size: 13))
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func matchLabel(_ match: ChapterMatchResult) -> String {
        var text = match.kind.label
        if match.kind == .fuzzy {
            text += " · 可信度 \(Int((match.confidence * 100).rounded()))%"
        }
        if match.kind == .manual {
            text += " · \(match.reason)"
        }
        return text
    }

    private func matchColor(_ kind: ChapterMatchKind) -> Color {
        switch kind {
        case .exact, .normalized: return .green
        case .fuzzy, .manual: return .orange
        case .ambiguous, .unmatched: return .red
        }
    }

    private func offsetText(_ plan: RemoteSourceSwitchPlan) -> String {
        if plan.preservedOffset > 0 {
            return "章内位置：按原字符位置（约 \(plan.preservedOffset) 字）恢复，不同书源分段可能不同，位置为近似值。"
        }
        return "章内位置：从本章开头开始阅读。"
    }

    /// 章节名本身可能已经带「第 N 章」，拼编号时避免出现「第 500 章 第500章 …」。
    private func chapterLine(index: Int, title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("第") || trimmed.lowercased().hasPrefix("chapter") {
            return trimmed
        }
        return "第 \(index + 1) 章  \(trimmed)"
    }

    /// 书源返回的地址可能带 `,{options}` 请求块，展示时只留地址本身（数据层仍完整保留）。
    private func displayURL(_ text: String) -> String {
        if let range = text.range(of: ",{") { return String(text[..<range.lowerBound]) }
        return text
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 13))
                .lineLimit(3)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 步骤四：完成

    @ViewBuilder
    private var doneStep: some View {
        List {
            if let info = vm.success {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(.green)
                        Text("换源完成")
                            .font(.system(size: 17, weight: .semibold))
                        Text("《\(vm.origin.bookTitle)》现在来自「\(info.sourceName)」")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }

                Section("换源结果") {
                    labeled("来源书源", info.sourceName)
                    labeled("目录", "\(info.chapterCount) 章")
                    labeled("阅读位置", chapterLine(index: info.chapterNumber - 1, title: info.chapterTitle))
                    labeled("匹配方式", info.matchKind.label)
                    if info.preservedOffset > 0 {
                        labeled("章内位置", "按约 \(info.preservedOffset) 字恢复")
                    } else {
                        labeled("章内位置", "从本章开头开始")
                    }
                }

                Section {
                    Button {
                        readingBook = book
                    } label: {
                        HStack {
                            Spacer()
                            Text("继续阅读")
                                .font(.system(size: 15, weight: .semibold))
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("完成") { dismiss() }
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var missingLinkState: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.orange)
            Text("这本书缺少来源信息")
                .font(.system(size: 15, weight: .medium))
            Text("无法确定当前书源，请删除后重新加入书架。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func commit() {
        vm.commit(context: context)
    }

}

// MARK: - 章节选择

/// 手动选章：目标目录可能上万章，用 List 懒加载 + 关键字过滤，不做一次性视图构建。
struct ChapterPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings

    let titles: [String]
    let selectedIndex: Int?
    let onPick: (Int) -> Void

    @State private var query = ""

    private var filtered: [(index: Int, title: String)] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return titles.enumerated().map { ($0.offset, $0.element) }
        }
        return titles.enumerated().compactMap { index, title in
            title.localizedCaseInsensitiveContains(trimmed) ? (index, title) : nil
        }
    }

    var body: some View {
        NavigationStack {
            List(filtered, id: \.index) { item in
                Button {
                    onPick(item.index)
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        Text("\(item.index + 1)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                        Text(item.title)
                            .font(.system(size: 13.5))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if selectedIndex == item.index {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(hex: appSettings.appAccentHex))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .navigationTitle("选择章节（\(titles.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索章节名")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }
}
