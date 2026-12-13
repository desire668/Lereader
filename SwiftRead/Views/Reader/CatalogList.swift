import SwiftUI

/// 章节目录列表。
///
/// 小说阅读器、漫画阅读器与书籍详情页共用这一份列表：样式、搜索、
/// 当前章高亮、滚动定位和缓存灰显只有一套实现。
struct CatalogList: View {
    let entries: [CatalogEntry]
    /// 当前阅读章节的稳定 ID；没有阅读记录时传 nil。
    var currentKey: String?
    /// 本地书 / 无法取稳定 ID 时的章节索引。
    var currentIndex: Int?
    /// 当前章高亮色（阅读主题色）。
    var accent: Color
    /// 正文尚未缓存的章节索引；nil 表示全部按已缓存显示（本地书）。
    var cachedChapterIndexes: Set<Int>?
    /// 搜索占位文案。
    var searchPrompt: String = "搜索章节"
    /// 目录不完整等需要告知用户的情况；正常目录不显示。
    var footerNote: String? = nil
    var onSelect: (CatalogEntry) -> Void

    @State private var query = ""

    private var filtered: [CatalogEntry] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return entries }
        return entries.filter { $0.title.localizedCaseInsensitiveContains(keyword) }
    }

    private var currentEntry: CatalogEntry? {
        entries.first(where: isCurrent)
    }

    /// 稳定 ID 在当前目录里找不到（目录刷新 / 章节被删）时退回索引，
    /// 避免有阅读记录却整页没有高亮。
    private var effectiveKey: String? {
        let key = currentKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key, !key.isEmpty else { return nil }
        return entries.contains { $0.chapterKey == key } ? key : nil
    }

    private func isCurrent(_ entry: CatalogEntry) -> Bool {
        if let effectiveKey {
            return entry.matchesCurrent(chapterKey: effectiveKey, chapterIndex: nil)
        }
        return entry.matchesCurrent(chapterKey: nil, chapterIndex: currentIndex)
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    if filtered.isEmpty {
                        Text(entries.isEmpty ? "这本书没有可用的目录" : "没有匹配的章节")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(filtered) { entry in
                        row(entry)
                    }
                } footer: {
                    if let footerNote {
                        Text(footerNote)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.plain)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: searchPrompt)
            .autocorrectionDisabled()
            .onAppear { locateCurrent(proxy) }
            .onChange(of: entries.count) { _, _ in locateCurrent(proxy) }
            .onChange(of: currentKey) { _, _ in locateCurrent(proxy) }
            .onChange(of: currentIndex) { _, _ in locateCurrent(proxy) }
            .onChange(of: query) { _, newValue in
                guard newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                locateCurrent(proxy)
            }
        }
    }

    /// 单行目录项。未缓存正文的章节用次级灰显示，当前章高亮优先。
    @ViewBuilder
    private func row(_ entry: CatalogEntry) -> some View {
        let isCurrent = isCurrent(entry)
        let cached = cachedChapterIndexes.map { set in
            guard let index = entry.chapterIndex else { return true }
            return set.contains(index)
        } ?? true

        Button {
            onSelect(entry)
        } label: {
            HStack(spacing: 8) {
                if isCurrent {
                    Capsule()
                        .fill(accent)
                        .frame(width: 3, height: 14)
                }
                Text(entry.title)
                    .font(.system(size: 14, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? accent : (cached ? .primary : .secondary))
                    .lineLimit(2)
                    .padding(.leading, CGFloat(min(entry.level, 3)) * 14)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isCurrent ? accent.opacity(0.08) : Color.clear)
    }

    /// 把目录滚动到当前章节。输入搜索词时不打扰用户正在筛选的列表。
    private func locateCurrent(_ proxy: ScrollViewProxy) {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let target = currentEntry else { return }
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo(target.id, anchor: .center)
            }
        }
    }
}

/// 详情页目录标题右侧的统一入口。
struct CatalogHeaderLink: View {
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text("查看全部目录")
                    .font(.system(size: 12))
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(color)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(CatalogLinkButtonStyle())
    }
}

private struct CatalogLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

/// 目录页加载状态。
enum CatalogLoadState: Equatable {
    case loading
    case loaded
    case empty
    case failed(String)
}

/// 目录为空 / 失败 / 加载中的占位页。
struct CatalogStateView: View {
    let state: CatalogLoadState
    var retry: (() -> Void)?

    var body: some View {
        Group {
            switch state {
            case .loading:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载目录…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            case .empty:
                Text("目录为空")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            case .failed(let message):
                VStack(spacing: 12) {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    if let retry {
                        Button("重试", action: retry)
                            .buttonStyle(.bordered)
                    }
                }
            case .loaded:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
