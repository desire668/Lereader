import SwiftUI

struct SearchSheet: View {
    @ObservedObject var vm: ReaderViewModel
    let onSelect: (SearchResult) -> Void
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    @State private var query: String

    private var accent: Color {
        Color(hex: appSettings.appAccentHex).legibleOnDark(colorScheme == .dark)
    }

    init(vm: ReaderViewModel,
         initialQuery: String = "",
         onSelect: @escaping (SearchResult) -> Void) {
        self.vm = vm
        self.onSelect = onSelect
        _query = State(initialValue: initialQuery)
    }
    @State private var results: [SearchResult] = []
    @State private var isSearching = false
    @State private var searchProgress: Double = 0
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索全书内容", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($focused)
                        .onSubmit { startSearch() }
                        .onChange(of: query) { _, _ in scheduleSearch() }
                    if !query.isEmpty {
                        Button {
                            query = ""
                            results = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if isSearching {
                    ProgressView(value: searchProgress)
                        .tint(accent)
                        .padding(.horizontal, 16)
                }

                if results.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.secondary)
                        Text(isSearching ? "正在搜索…" : (query.isEmpty ? "输入关键词，搜索整本书" : "没有找到相关内容"))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    List {
                        Section {
                            ForEach(results) { result in
                                Button {
                                    onSelect(result)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(result.chapterTitle)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(accent)
                                        Text(result.snippet)
                                            .font(.system(size: 13))
                                            .foregroundStyle(.primary)
                                            .lineLimit(3)
                                    }
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            Text("\(results.count) 条结果")
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("全文搜索")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                focused = true
                if !query.trimmed.isEmpty { scheduleSearch() }
            }
            .onDisappear { searchTask?.cancel() }
        }
        .tint(accent)
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        guard query.trimmed.count >= 1 else {
            results = []
            isSearching = false
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled else { return }
            await performSearch()
        }
    }

    private func startSearch() {
        searchTask?.cancel()
        searchTask = Task { await performSearch() }
    }

    private func performSearch() async {
        let term = query.trimmed
        guard !term.isEmpty else { return }
        isSearching = true
        searchProgress = 0
        let found = await vm.search(term) { value in
            Task { @MainActor in searchProgress = value }
        }
        guard !Task.isCancelled else { return }
        results = found
        isSearching = false
        searchProgress = 1
    }
}
