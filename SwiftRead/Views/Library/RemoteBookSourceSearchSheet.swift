import SwiftUI
import SwiftData

/// 半屏多源换源 Sheet：详情页底部来源卡片与阅读器「更多 - 换源」共用这一个界面。
///
/// 打开即自动并发搜索所有可用书源，用户只需要在结果里点一条。
/// 结果行只展示两个字段：书源名称 + 该来源当前目录的最后一章。
struct RemoteBookSourceSearchSheet: View {
    let book: Book
    /// 换源成功后的回调：详情页刷新来源与目录，阅读器重新打开新来源的正文。
    var onSwitched: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings

    @StateObject private var vm: RemoteBookSourceSearchViewModel
    @State private var didNotifySwitch = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    init(book: Book, onSwitched: @escaping () -> Void = {}) {
        self.book = book
        self.onSwitched = onSwitched
        let link = book.remoteLink
        let snapshot = RemoteCatalogStore.load(bookID: book.id)
        // 只有快照仍属于当前来源时才拿它当「当前来源的最新章」，否则宁可不显示。
        let latest = snapshot?.sourceURL == link?.sourceURL ? snapshot?.entries.last?.name : nil
        _vm = StateObject(wrappedValue: RemoteBookSourceSearchViewModel(
            bookTitle: book.title,
            author: book.displayAuthor,
            currentSourceURL: link?.sourceURL ?? "",
            currentSourceName: link?.sourceName ?? book.publisher,
            currentLatestChapter: latest))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            statusBar
            Divider().opacity(0.35)
            resultList
        }
        .task { vm.begin(sources: BookSourceStore.shared.sources) }
        .onDisappear { vm.cancelAll() }
        .onChange(of: vm.phase) { _, phase in
            guard case .switchSucceeded = phase, !didNotifySwitch else { return }
            didNotifySwitch = true
            onSwitched()
            // 留一点时间让用户看到「已切换到 …」，再自动收起。
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                dismiss()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.regularMaterial)
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(spacing: 14) {
            Button {
                vm.restart(sources: BookSourceStore.shared.sources)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(vm.isSwitching)
            .accessibilityLabel("重新搜索")

            VStack(spacing: 2) {
                Text(book.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text("选择要切换的书源")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)

            Button {
                vm.stop()
            } label: {
                Image(systemName: vm.isSearching ? "stop.circle.fill" : "stop.circle")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(vm.isSearching ? AnyShapeStyle(accent) : AnyShapeStyle(Color.secondary))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!vm.isSearching)
            .accessibilityLabel("停止搜索")
        }
        .padding(.horizontal, 14)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    // MARK: - 搜索状态

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if vm.isSearching {
                    ProgressView().controlSize(.small)
                } else if case .switchSucceeded = vm.phase {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                } else if vm.isFailure {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                }

                Text(vm.statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(vm.isFailure ? Color.orange : Color.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 8)

                if vm.totalCount > 0 {
                    Text("\(vm.completedCount)/\(vm.totalCount)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            ProgressView(value: vm.progressFraction)
                .tint(vm.isFailure ? .orange : accent)
                .opacity(vm.isSwitching ? 0.35 : 1)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
        .animation(.easeInOut(duration: 0.2), value: vm.completedCount)
        .animation(.easeInOut(duration: 0.2), value: vm.phase)
    }

    // MARK: - 结果列表

    private var resultList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(vm.rows) { row in
                    Button {
                        switchTo(row)
                    } label: {
                        rowView(row)
                    }
                    .buttonStyle(.plain)
                    .disabled(row.isCurrent || vm.isSwitching)
                    .accessibilityHint(row.isCurrent ? "当前来源，不能作为换源目标" : "换到该来源")

                    Divider()
                        .opacity(0.35)
                        .padding(.leading, 18)
                }

                if vm.rows.isEmpty {
                    emptyState
                } else if vm.rows.count == 1, vm.isSearching {
                    searchingHint
                }
            }
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
    }

    private func rowView(_ row: RemoteBookSourceSearchViewModel.Row) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(row.sourceName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(row.isCurrent ? Color.secondary : Color.primary)
                        .lineLimit(1)

                    if row.isCurrent {
                        Text("当前")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.14), in: Capsule())
                    }
                }

                Text(row.chapterText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }

            Spacer(minLength: 8)

            if vm.switchingRowID == row.id {
                ProgressView().controlSize(.small)
            } else if !row.isCurrent {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: vm.isFailure ? "antenna.radiowaves.left.and.right.slash" : "magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(vm.isFailure ? "暂时没有可用的换源结果" : "没有找到匹配的书源")
                .font(.system(size: 13, weight: .medium))
            Text("原书源与阅读进度都已保留")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    private var searchingHint: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在并发搜索其他书源…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 28)
    }

    // MARK: - 换源

    private func switchTo(_ row: RemoteBookSourceSearchViewModel.Row) {
        // 本地书籍没有远程书源可切：允许打开面板查看搜索结果，但不执行换源。
        guard book.isRemote else { return }
        guard !row.isCurrent, !vm.isSwitching else { return }
        Task {
            await vm.select(row) { hit, source in
                let outcome = try await RemoteBookSourceSwitcher.switchSource(book: book,
                                                                             hit: hit,
                                                                             source: source,
                                                                             context: context)
                return outcome.chapterCount
            }
        }
    }
}
