import SwiftUI

private enum ModelsSection: String, CaseIterable, Identifiable {
    case account
    case models
    case providers

    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: return NSLocalizedString("Account", comment: "")
        case .models: return NSLocalizedString("Models", comment: "")
        case .providers: return NSLocalizedString("Providers", comment: "")
        }
    }

    var symbol: String {
        switch self {
        case .account: return "person.crop.circle"
        case .models: return "sparkles.rectangle.stack"
        case .providers: return "square.stack.3d.up"
        }
    }
}

struct ProvidersView: View {
    @EnvironmentObject var providerStore: ProviderStore
    @EnvironmentObject var server: ServerManager
    @State private var section: ModelsSection = .models
    @State private var editingProvider: ProviderEntry?
    @State private var showEditor = false
    @State private var selectedDefault = ""
    @State private var devecoSignedIn = false
    @State private var authBusy = false
    @State private var authMessage = ""
    @State private var modelSearch = ""
    @State private var catalogSearch = ""
    @State private var showAllCatalog = false
    /// Latched when the editor opens. Deriving it from `editingProvider.id`
    /// inside the sheet made the ID field disable itself the moment the user
    /// typed the first character (id became non-empty → isNew flipped false),
    /// so a hand-typed provider id could never be finished.
    @State private var editorIsNew = false

    private static let freeModelIDs: Set<String> = [
        "deveco/DeepSeek-V4.1-Flash-1017",
        "deveco/GLM-5.3",
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                sectionSidebar
                Divider()
                Group {
                    switch section {
                    case .account: accountPane
                    case .models: modelsPane
                    case .providers: providersPane
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showEditor) {
            if let editingProvider {
                ProviderEditorView(
                    provider: Binding(
                        get: { self.editingProvider ?? editingProvider },
                        set: { self.editingProvider = $0 }
                    ),
                    isNew: editorIsNew,
                    existingIDs: Set(providerStore.providers.map(\.id)),
                    onSave: {
                        Task {
                            let ok = await providerStore.save(editingProvider)
                            if ok { showEditor = false }
                        }
                    },
                    onCancel: { showEditor = false }
                )
            }
        }
        .onAppear { selectedDefault = providerStore.defaultModel }
        .task { await refreshAuthState() }
        .onChange(of: providerStore.defaultModel) { selectedDefault = $0 }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(NSLocalizedString("Models & Providers", comment: ""))
                    .font(.title3.weight(.semibold))
                Text(NSLocalizedString(
                    "Choose a model for new sessions. Advanced provider settings are kept separate.",
                    comment: ""
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if section == .providers {
                Button {
                    addProvider()
                } label: {
                    Label(NSLocalizedString("Add Provider", comment: ""), systemImage: "plus")
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Theme.canvas)
    }

    private var sectionSidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(ModelsSection.allCases) { item in
                Button {
                    section = item
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 18)
                        Text(item.title)
                            .font(.system(size: 12.5, weight: section == item ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    .background(
                        Rectangle()
                            .fill(section == item ? Theme.refinedSelectedFill : Color.clear)
                    )
                    .overlay(alignment: .leading) {
                        if section == item {
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: 2)
                        }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(section == item ? Color.primary : Color.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 16)
        .padding(.horizontal, 10)
        .frame(width: 150)
        .background(Theme.sidebarFill)
    }

    private var accountPane: some View {
        SettingsPageScroll {
            SettingsGroupCard(
                title: NSLocalizedString("Huawei DevEco Account", comment: ""),
                subtitle: NSLocalizedString(
                    "Sign in to use built-in Huawei models. Free and paid models become available automatically after sign-in.",
                    comment: ""
                )
            ) {
                HStack(spacing: 12) {
                    Image(systemName: devecoSignedIn ? "checkmark.seal.fill" : "person.crop.circle.badge.questionmark")
                        .font(.system(size: 28))
                        .foregroundStyle(devecoSignedIn ? Color.green : Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(devecoSignedIn
                             ? NSLocalizedString("Signed in", comment: "")
                             : NSLocalizedString("Not signed in", comment: ""))
                            .font(.system(size: 14, weight: .semibold))
                        Text(devecoSignedIn
                             ? NSLocalizedString("Built-in Huawei models are available in the model picker.", comment: "")
                             : NSLocalizedString("Use the official deveco CLI in the background. No terminal window is opened.", comment: ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    if devecoSignedIn {
                        Button(NSLocalizedString("Sign Out", comment: "")) {
                            runAuthAction {
                                try await ProviderAuthService.logout(provider: "deveco")
                            }
                        }
                    } else {
                        Button(NSLocalizedString("Sign in with Huawei", comment: "")) {
                            runAuthAction(isLogin: true) {
                                try await ProviderAuthService.login(provider: "deveco")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .disabled(authBusy)

                if authBusy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(NSLocalizedString(
                            "Opening Huawei authorization page. Complete sign-in in your browser…",
                            comment: ""
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                if !authMessage.isEmpty {
                    Text(authMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            SettingsGroupCard(
                title: NSLocalizedString("How model configuration works", comment: ""),
                subtitle: NSLocalizedString(
                    "Codex-style: pick a model in the composer; keep credentials and provider details here.",
                    comment: ""
                )
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    explainerRow(
                        number: "1",
                        text: NSLocalizedString(
                            "Sign in with your Huawei account. The app runs the official CLI for you.",
                            comment: ""
                        )
                    )
                    explainerRow(
                        number: "2",
                        text: NSLocalizedString(
                            "Open the model picker in the composer and choose an official Huawei model.",
                            comment: ""
                        )
                    )
                    explainerRow(
                        number: "3",
                        text: NSLocalizedString(
                            "Paid models use the same Huawei account. Billing is handled by Huawei.",
                            comment: ""
                        )
                    )
                }
            }
        }
    }

    private var modelsPane: some View {
        SettingsPageScroll {
            SettingsGroupCard(
                title: NSLocalizedString("Default model", comment: ""),
                subtitle: NSLocalizedString("Used when a session has no explicit model.", comment: "")
            ) {
                HStack(spacing: 10) {
                    Picker("", selection: $selectedDefault) {
                        Text(NSLocalizedString("None", comment: "")).tag("")
                        ForEach(providerStore.allModelChoices) { choice in
                            Text("\(choice.provider) · \(choice.name)").tag(choice.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)

                    Button(NSLocalizedString("Apply", comment: "")) {
                        Task { await providerStore.setDefaultModel(selectedDefault) }
                    }
                    .disabled(selectedDefault == providerStore.defaultModel)
                }
            }

            SettingsGroupCard(
                title: NSLocalizedString("Huawei models", comment: ""),
                subtitle: huaweiModelsSubtitle
            ) {
                if !devecoSignedIn {
                    Button(NSLocalizedString("Sign in with Huawei", comment: "")) {
                        section = .account
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if huaweiModels.isEmpty {
                    Text(NSLocalizedString("No Huawei models were reported by the server.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredHuaweiModels) { model in
                        modelRow(model)
                    }
                }
            }

            SettingsGroupCard(
                title: NSLocalizedString("All available models", comment: ""),
                subtitle: NSLocalizedString(
                    "Models from the local server and configured providers. Search by name, provider, or ID.",
                    comment: ""
                )
            ) {
                TextField(NSLocalizedString("Search models", comment: ""), text: $modelSearch)
                    .textFieldStyle(.roundedBorder)
                LazyVStack(spacing: 8) {
                    ForEach(filteredAllModels.prefix(40)) { model in
                        modelRow(model, showProvider: true)
                    }
                }
                if filteredAllModels.count > 40 {
                    Text(String(
                        format: NSLocalizedString("%lld more models are available from the composer picker.", comment: ""),
                        filteredAllModels.count - 40
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var providersPane: some View {
        SettingsPageScroll {
            SettingsGroupCard(
                title: NSLocalizedString("Configured providers", comment: ""),
                subtitle: NSLocalizedString(
                    "Custom OpenAI-compatible endpoints saved in the local deveco config.",
                    comment: ""
                )
            ) {
                if providerStore.providers.isEmpty {
                    Text(NSLocalizedString("No custom providers configured.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(providerStore.providers) { provider in
                    configuredProviderRow(provider)
                }
                Button {
                    addProvider()
                } label: {
                    Label(NSLocalizedString("Add custom provider", comment: ""), systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }

            SettingsGroupCard(
                title: NSLocalizedString("Available providers", comment: ""),
                subtitle: NSLocalizedString("Built-in and plugin providers reported by deveco.", comment: "")
            ) {
                HStack {
                    TextField(NSLocalizedString("Search providers", comment: ""), text: $catalogSearch)
                        .textFieldStyle(.roundedBorder)
                    Text(String(
                        format: NSLocalizedString("%lld providers", comment: "provider count"),
                        providerStore.catalog.count
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if filteredCatalog.isEmpty {
                    Text(NSLocalizedString("No matching providers.", comment: ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LazyVStack(spacing: 8) {
                    ForEach(visibleCatalog) { item in
                        catalogRow(item)
                    }
                }
                if !catalogSearch.isEmpty && filteredCatalog.count > visibleCatalog.count {
                    Button(String(
                        format: NSLocalizedString("Show %lld more", comment: ""),
                        filteredCatalog.count - visibleCatalog.count
                    )) {
                        showAllCatalog = true
                    }
                    .buttonStyle(.borderless)
                } else if catalogSearch.isEmpty && providerStore.catalog.count > visibleCatalog.count {
                    Button(String(
                        format: NSLocalizedString("Show all %lld providers", comment: ""),
                        providerStore.catalog.count
                    )) {
                        showAllCatalog = true
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func explainerRow(number: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(number)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color.accentColor, in: Circle())
            Text(text)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func modelRow(_ model: ModelChoice, showProvider: Bool = false) -> some View {
        let isFree = Self.freeModelIDs.contains(model.id)
        let isDefault = providerStore.defaultModel == model.id
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if isFree {
                        Text(NSLocalizedString("Free", comment: ""))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.10), in: Capsule())
                    }
                }
                Text(showProvider ? "\(model.provider) · \(model.id)" : model.id)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(compactTokenCount(Double(model.contextWindow)))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            if model.reasoning {
                Text(NSLocalizedString("reasoning", comment: ""))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.chipFill, in: Capsule())
            }
            if isDefault {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                    Text(NSLocalizedString("Current", comment: ""))
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(minWidth: 56, minHeight: 24)
            } else {
                Button(NSLocalizedString("Use", comment: "")) {
                    Task { await providerStore.setDefaultModel(model.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minWidth: 56, minHeight: 24)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func configuredProviderRow(_ provider: ProviderEntry) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                SettingDetailRow(title: NSLocalizedString("Base URL", comment: ""), value: provider.baseURL.isEmpty ? "—" : provider.baseURL)
                SettingDetailRow(title: NSLocalizedString("API key", comment: ""), value: provider.apiKey.isEmpty ? "—" : String(repeating: "•", count: min(provider.apiKey.count, 12)))
                Divider()
                ForEach(provider.models) { model in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name)
                            Text(model.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(String(
                            format: NSLocalizedString("%lldk ctx", comment: "model context window"),
                            model.context / 1000
                        ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.leading, 8)
            .padding(.vertical, 6)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.name)
                        .font(.system(size: 13, weight: .medium))
                    Text(provider.id)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(String(
                    format: NSLocalizedString("%lld models", comment: "provider model count"),
                    provider.models.count
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    editingProvider = provider
                    editorIsNew = false
                    showEditor = true
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.plain)
                Button(role: .destructive) {
                    Task { await providerStore.delete(provider) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(NSLocalizedString("Delete provider", comment: ""))
                .disabled(providerStore.isSaving)
            }
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func catalogRow(_ item: CatalogProvider) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(.system(size: 13, weight: .medium))
                Text(item.source ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(String(
                format: NSLocalizedString("%lld models", comment: "provider model count"),
                item.modelCount
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let envKey = item.env?.first, !envKey.isEmpty {
                Text(envKey)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !providerStore.providers.contains(where: { $0.id == item.id }),
               let template = providerStore.providerFromCatalog(item) {
                Button(NSLocalizedString("Configure", comment: "")) {
                    editingProvider = template
                    editorIsNew = false
                    showEditor = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minWidth: 66, minHeight: 24)
            }
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func addProvider() {
        editingProvider = ProviderEntry(
            id: "",
            name: "",
            npm: "@ai-sdk/openai-compatible",
            rawOptions: [:],
            rawModels: [:],
            models: []
        )
        editorIsNew = true
        showEditor = true
    }

    private func refreshAuthState() async {
        ProviderAuthService.ensureCredentialAvailableToServer()
        await providerStore.refreshCredentialCatalogIfNeeded()
        devecoSignedIn = ProviderAuthService.hasDevecoCredential()
    }

    private func runAuthAction(isLogin: Bool = false, _ action: @escaping () async throws -> Void) {
        authBusy = true
        authMessage = ""
        Task {
            do {
                let wasSignedIn = devecoSignedIn
                try await action()
                await refreshAuthState()
                authMessage = NSLocalizedString(
                    "Authentication updated. The local server is refreshing its model list.",
                    comment: ""
                )
                if isLogin || (wasSignedIn && !devecoSignedIn) || server.state == .running {
                    _ = await server.restartForProviderRefresh()
                }
                await providerStore.load()
            } catch {
                authMessage = error.localizedDescription
            }
            authBusy = false
        }
    }

    private var huaweiModels: [ModelChoice] {
        providerStore.catalog
            .first { $0.id == "deveco" }?
            .modelChoices() ?? []
    }

    private var filteredHuaweiModels: [ModelChoice] {
        guard !modelSearch.isEmpty else { return huaweiModels }
        return huaweiModels.filter { $0.name.localizedCaseInsensitiveContains(modelSearch) || $0.id.localizedCaseInsensitiveContains(modelSearch) }
    }

    private var filteredAllModels: [ModelChoice] {
        let query = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return providerStore.allModelChoices }
        return providerStore.allModelChoices.filter { choice in
            choice.name.localizedCaseInsensitiveContains(query)
                || choice.provider.localizedCaseInsensitiveContains(query)
                || choice.id.localizedCaseInsensitiveContains(query)
        }
    }

    private var huaweiModelsSubtitle: String {
        if !devecoSignedIn {
            return NSLocalizedString("Sign in first, then all built-in Huawei models appear here.", comment: "")
        }
        return NSLocalizedString(
            "Free and paid official models are managed by Huawei. Sign in is enough; no API key is needed here.",
            comment: ""
        )
    }

    private var filteredCatalog: [CatalogProvider] {
        let query = catalogSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return providerStore.catalog }
        return providerStore.catalog.filter { item in
            if item.displayName.localizedCaseInsensitiveContains(query) { return true }
            if (item.source ?? "").localizedCaseInsensitiveContains(query) { return true }
            return (item.env ?? []).contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private var visibleCatalog: [CatalogProvider] {
        if showAllCatalog || !catalogSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return filteredCatalog
        }
        return Array(filteredCatalog.prefix(12))
    }
}

private struct SettingsPageScroll<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
            }
            .frame(maxWidth: 840, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(22)
        }
        .background(Theme.canvas)
    }
}

private struct SettingsGroupCard<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Theme.refinedCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.refinedCardStroke)
        )
    }
}

private struct SettingDetailRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }
}
