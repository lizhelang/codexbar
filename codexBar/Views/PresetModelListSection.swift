import SwiftUI

/// 预设厂商的完整模型目录：打开时读取，可搜索，点击即填入模型 ID。
struct PresetModelListSection: View {
    let url: URL
    @Binding var modelID: String

    @State private var models: [CodexBarOpenRouterModel] = []
    @State private var searchText = ""
    @State private var isLoading = false
    @State private var loadFailed = false

    private var filteredModels: [CodexBarOpenRouterModel] {
        let search = self.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard search.isEmpty == false else { return self.models }
        return self.models.filter {
            $0.id.localizedCaseInsensitiveContains(search) || $0.name.localizedCaseInsensitiveContains(search)
        }
    }

    private var statusText: String {
        if self.isLoading { return L.presetModelListLoading }
        if self.loadFailed { return L.presetModelListFailed }
        return L.presetModelListCount(self.filteredModels.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(L.presetModelListSearch, text: $searchText)
                Text(self.statusText)
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.secondary)
                if self.loadFailed {
                    Button(L.presetModelListRetry) {
                        Task { await self.load() }
                    }
                    .controlSize(.small)
                }
            }

            List(self.filteredModels) { model in
                Button {
                    self.modelID = model.id
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name)
                                .font(MenuSurface.font(size: 11, weight: .medium))
                            Text(model.id)
                                .font(MenuSurface.font(size: 9))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        if model.id == self.modelID {
                            Image(systemName: "checkmark")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.inset)
            .frame(minHeight: 180, maxHeight: 240)
        }
        .task { await self.load() }
    }

    private func load() async {
        self.isLoading = true
        self.loadFailed = false
        defer { self.isLoading = false }
        do {
            self.models = try await ProviderPresetModelListService().fetchModels(from: self.url)
        } catch {
            self.loadFailed = Task.isCancelled == false
        }
    }
}
