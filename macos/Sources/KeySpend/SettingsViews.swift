import SwiftUI
import KeySpendKit

/// Settings are a route in the menu-bar popover, not a detached preferences
/// window. That keeps the interaction predictable for an accessory app.
struct APIListView: View {
    @Bindable var model: AppModel
    @State private var pendingRemoval: Provider?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: "Settings", onBack: { model.go(.usage) }) {
                Button {
                    model.go(.editor(.new))
                } label: {
                    Text("Add key")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.borderless)
                .disabled(!model.settings.canAddMore)
            }

            Divider()

            if model.settings.keyProviders.isEmpty {
                ContentUnavailableView(
                    "No keys yet",
                    systemImage: "key.slash",
                    description: Text("Add your API key to see how much budget is left.")
                )
                .font(.system(size: 12))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.settings.keyProviders) { provider in
                        HStack(spacing: 4) {
                            Button {
                                model.go(.editor(.existing(provider)))
                            } label: {
                                APIListRow(provider: provider, state: model.coordinator.state(for: provider))
                            }
                            .buttonStyle(.plain)
                            if pendingRemoval?.id == provider.id {
                                Button("Cancel") { pendingRemoval = nil }
                                    .buttonStyle(.borderless)
                                Button("Remove") {
                                    model.settings.remove(id: provider.id)
                                    model.coordinator.remove(id: provider.id)
                                    pendingRemoval = nil
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                            } else if model.coordinator.state(for: provider).isFailing {
                                Button { pendingRemoval = provider } label: {
                                    Image(systemName: "trash").font(.system(size: 11))
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                                .help("Remove key")
                                .padding(.horizontal, 4)
                            }
                        }
                    }
                }
                .padding(6)
            }

            Divider()
            SubscriptionsSection(model: model)
            Divider()
            AlertsSection(model: model)
            Divider()
            // Footer: version and update check, in one compact line.
            GeneralSettings(model: model)
        }
    }
}

private struct APIListRow: View {
    let provider: Provider
    let state: ProviderState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.horizontal")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            Text(provider.displayName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            statusText
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .contentShape(.rect)
        .background(.quaternary, in: .rect(cornerRadius: 7))
    }

    @ViewBuilder
    private var statusText: some View {
        if state.isInvalidKey {
            Label("Key not valid", systemImage: "xmark.octagon.fill")
                .font(.system(size: 10)).foregroundStyle(.red)
        } else if state.isFailing {
            Label("Can't read usage", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 10)).foregroundStyle(.orange)
        } else if state.isBlocked {
            Text("Exhausted").font(.system(size: 10)).foregroundStyle(.orange)
        } else if let binding = state.lastReading?.shown(provider.displayLevel), binding.fractionUsed != nil {
            Text(Formatting.left(binding))
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
        } else if let balance = state.lastReading?.balance {
            Text("\(Formatting.money(balance.amount, balance.currency)) left")
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
        } else {
            Text("—").font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }
}

struct ProviderEditor: View {
    @Bindable var model: AppModel
    let target: AppModel.EditorTarget
    /// No keys exist yet: the panel opens straight onto this form, so it
    /// explains itself and has nowhere to go "back" to.
    var isFirstRun = false

    @State private var kind: AdapterKind
    @State private var name: String
    @State private var baseURL: String
    @State private var apiKey = ""
    /// The saved key, read from Keychain while this screen is open (for the
    /// mask, Show and Copy); dropped when it closes.
    @State private var savedKey: String?
    @State private var revealed = false
    @State private var copied = false
    @State private var error: String?
    @State private var showDeleteConfirmation = false
    @State private var isSaving = false
    @State private var test: TestState = .idle
    @State private var displayLevel: DisplayLevel
    /// Identifies the latest test; an older test finishing late is ignored.
    @State private var testRun = UUID()
    /// The last successful test's reading and the inputs it was made with,
    /// so Save can use it instead of repeating the same heavy lookup.
    @State private var testedReading: (inputs: String, reading: UsageReading)?
    /// An address that didn't answer like a LiteLLM server, after the user was
    /// told so. Saving it once more is their decision.
    @State private var unconfirmedAddress: String?

    enum TestState: Equatable {
        case idle, testing
        case passed(String)
        /// Works, but the budget is used up (orange).
        case exhausted(String)
        case failed(String)
    }

    init(model: AppModel, target: AppModel.EditorTarget, isFirstRun: Bool = false) {
        self.model = model
        self.target = target
        self.isFirstRun = isFirstRun
        if let draft = model.editorDraft, draft.target == target {
            // Back after the panel closed mid-entry: pick up where they left off.
            _kind = State(initialValue: draft.kind)
            _name = State(initialValue: draft.name)
            _baseURL = State(initialValue: draft.baseURL)
            _apiKey = State(initialValue: draft.apiKey)
            _displayLevel = State(initialValue: draft.displayLevel)
            return
        }
        switch target {
        case .new:
            _kind = State(initialValue: .litellm)
            _name = State(initialValue: "")
            _baseURL = State(initialValue: "")
            _displayLevel = State(initialValue: .account)
        case .existing(let provider):
            _kind = State(initialValue: provider.adapter)
            _name = State(initialValue: provider.displayName)
            _baseURL = State(initialValue: provider.baseURL)
            _displayLevel = State(initialValue: provider.displayLevel)
        }
    }

    // MARK: - Automatic key check

    /// Checks the address and key against the server by itself, shortly
    /// after both are filled in (no button needed), and shows the result.
    /// Nothing is stored.
    @ViewBuilder
    private var testConnectionRow: some View {
        HStack(spacing: 6) {
            switch test {
            case .idle:
                EmptyView()
            case .testing:
                ProgressView().controlSize(.small)
                Text("Checking your budget…").foregroundStyle(.secondary)
            case .passed(let detail):
                Label(detail, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .exhausted(let detail):
                Label(detail, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
            case .failed(let reason):
                Label(reason, systemImage: "xmark.circle.fill")
                    .foregroundStyle(.red)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10))
        .lineLimit(3)
        // Runs by itself shortly after an address and key are filled in or
        // changed (e.g. right after pasting), so the result is just there.

        // Any order: about a second after the last change to the address or
        // key, with both filled, check. Safe while typing, because autoCheck
        // first confirms the address is a LiteLLM server without the key.
        .task(id: kind.rawValue + "\u{0}" + baseURL + "\u{0}" + apiKey) { await autoCheck() }
    }

    /// Test checks a key you are about to save, so it needs one typed in.
    /// On Edit with the key field blank there's nothing new to test; the
    /// numbers above already show how the saved key is doing.
    private var canTest: Bool {
        (kind != .litellm || !baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
            && !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func runTest() {
        let typedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let probe = Provider(id: existing?.id ?? UUID(), displayName: name, baseURL: baseURL, adapter: kind)
        let url: URL
        do { url = try probe.validatedBaseURL() } catch let e as ProviderError {
            test = .failed(e.displayMessage); return
        } catch { test = .failed(ProviderError.badBaseURL.displayMessage); return }

        test = .testing
        let run = UUID()
        testRun = run
        let inputs = testInputs
        Task {
            let key = Redacted(typedKey)
            do {
                // The full lookup, not just the key: the key's own cap is
                // rarely the limit that applies (e.g. "0 of 100" while your
                // member budget is 43 of 100).
                let reading = try await AdapterFactory.gateway(for: kind, session: UsageCoordinator.leanSession)
                    .fetchUsage(baseURL: url, apiKey: key, knownOwner: nil)
                guard run == testRun else { return }  // superseded by a newer test
                testedReading = (inputs, reading)
                let shown = reading.shown(displayLevel)
                if let binding = reading.binding, binding.isExhausted, let limit = binding.limit {
                    test = .exhausted("Key works, but its budget is exhausted · "
                                      + "\(Formatting.dollars(binding.spent)) of \(Formatting.dollars(limit))")
                } else if let binding = shown, let limit = binding.limit {
                    // The budget this key will show on the home screen: the
                    // one that runs out first.
                    test = .passed("Connected · \(binding.scope.shortLabel) · "
                                   + "\(Formatting.dollars(binding.spent)) of "
                                   + "\(Formatting.dollars(limit)) used, \(Formatting.left(binding))")
                } else if let balance = reading.balance {
                    let left = "\(Formatting.money(balance.amount, balance.currency)) left"
                    test = balance.amount > 0 ? .passed("Connected · \(left)")
                        : .exhausted("Key works, but its balance is used up · \(left)")
                } else {
                    test = .passed("Connected · no budget limit set")
                }
            } catch let e as ProviderError {
                guard run == testRun else { return }
                if case .budgetExceeded = e {
                    test = .exhausted("Key works, but its budget is exhausted")
                } else {
                    test = .failed(e.shortMessage)
                }
            } catch {
                guard run == testRun else { return }
                test = .failed("Couldn't reach the server.")
            }
        }
    }

    /// The automatic check: shortly after a key is pasted (or the address is
    /// finished), test it and show the result. No button needed.
    private func autoCheck() async {
        test = .idle
        testRun = UUID()  // any test still running no longer applies
        guard canTest, !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        // Show progress straight away: the duplicate check below may wait
        // on a Keychain prompt, and a silent form looks broken.
        test = .testing
        // A key that's already saved needs no test, and shouldn't be saved twice.
        let run = testRun
        if let problem = await duplicateProblem(for: apiKey) {
            if run == testRun { test = .failed(problem) }  // ignore if superseded
            return
        }
        guard kind == .litellm else { return runTest() }
        if KeyField.containsKey(baseURL, typedKey: apiKey) {
            test = .failed(Self.misplacedKey)
            return
        }
        // Without the key: is this address a LiteLLM server at all?
        guard let url = try? Provider(displayName: name, baseURL: baseURL).validatedBaseURL() else {
            runTest()  // shows the address error (e.g. must be https)
            return
        }
        let isGateway = await LiteLLMAdapter.isGateway(url, session: UsageCoordinator.leanSession)
        guard !Task.isCancelled, run == testRun else { return }
        guard isGateway else {
            // Some gateways lock their health check behind login, so this is
            // "couldn't confirm", not "wrong": Save still checks with the key.
            unconfirmedAddress = baseURL
            test = .failed("Couldn't confirm a LiteLLM server at this address. Check it, or click Save to try anyway.")
            return
        }
        runTest()
    }

    private static let misplacedKey = "There's an API key in the name or address. Put it only in the API key field."

    /// Explains why a pasted key can't be saved here, if it is already saved:
    /// - Edit, same key as this entry already has: nothing would change.
    /// - Add or Edit, a key saved under another name: it would show twice.
    private func duplicateProblem(for typed: String) async -> String? {
        let ids = model.settings.keyProviders.map(\.id)
        guard let owner = await Task.detached(operation: { KeychainStore.owner(of: typed, among: ids) }).value
        else { return nil }
        if owner == existing?.id {
            return "This is already the saved key. Paste a new key to replace it."
        }
        let name = model.providers.first { $0.id == owner }?.displayName ?? "another entry"
        return "This key is already added as “\(name)”."
    }

    /// What a test result depends on: the address and the key as typed.
    private var testInputs: String {
        kind.rawValue + "\u{0}" + baseURL.trimmingCharacters(in: .whitespacesAndNewlines) + "\u{0}"
            + apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - API key field

    /// One field: the saved key masked as its placeholder ("sk-…wxyz"),
    /// Show and Copy inside it; pasting over it replaces the key.
    private var keyField: some View {
        let active = KeyField.activeKey(typed: apiKey, saved: savedKey)
        let placeholder = KeyField.placeholder(saved: savedKey, revealed: revealed, isNew: isNew)
        return HStack(spacing: 6) {
            Group {
                if revealed {
                    TextField(placeholder, text: $apiKey)
                } else {
                    SecureField(placeholder, text: $apiKey)
                }
            }
            .textFieldStyle(.plain)
            Button { revealed.toggle() } label: {
                Image(systemName: revealed ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .disabled(active == nil)
            .help(revealed ? "Hide key" : "Show key")
            .accessibilityLabel(revealed ? "Hide key" : "Show key")
            Button { copyKey(active) } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .disabled(active == nil)
            .help("Copy key (cleared from the clipboard after 60 seconds)")
            .accessibilityLabel("Copy key")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5).fill(.background.opacity(0.5)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
        .task(id: existing?.id) { await loadSavedKey() }
        // Never left revealed: hide when the panel closes or the screen goes.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            revealed = false
        }
        .onDisappear { revealed = false; savedKey = nil }
    }

    private func loadSavedKey() async {
        guard let id = existing?.id else { return }
        // Off the main thread: a Keychain read may wait on a prompt.
        savedKey = await Task.detached { (try? KeychainStore.load(for: id))??.reveal() }.value
    }

    private func copyKey(_ key: String?) {
        guard let key else { return }
        model.copyKey(key)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    /// A display preference, so it applies the moment the choice changes (no
    /// Save needed, and leaving the screen can't drop it).
    private func applyLevelNow(_ level: DisplayLevel) {
        guard let id = existing?.id,
              var stored = model.providers.first(where: { $0.id == id }),
              stored.displayLevel != level
        else { return }
        stored.displayLevel = level
        model.settings.update(stored)
    }

    private func rememberDraft() {
        model.editorDraft = .init(target: target, kind: kind, name: name, baseURL: baseURL, apiKey: apiKey,
                                  displayLevel: displayLevel)
    }

    /// Same server regardless of a trailing "/v1" or slash.
    private static func sameServer(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while t.hasSuffix("/") { t.removeLast() }
            if t.hasSuffix("/v1") { t.removeLast(3) }
            return t
        }
        return norm(a) == norm(b)
    }

    private var isNew: Bool {
        if case .new = target { return true }
        return false
    }

    private var existing: Provider? {
        if case .existing(let provider) = target { return provider }
        return nil
    }

    private var headerTitle: String {
        if isFirstRun { return "Welcome to KeySpend" }
        return isNew ? "Add key" : (existing?.displayName ?? "Edit key")
    }


    private var backAction: (() -> Void)? {
        if isFirstRun { return nil }
        return { back() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: headerTitle, showsMark: isFirstRun, onBack: backAction) {
                if isSaving {
                    ProgressView().controlSize(.small)
                    Text("Saving…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    if !isNew {
                        Button { showDeleteConfirmation = true } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove key")
                    }
                    Button("Save", action: save)
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .semibold))
                }
            }

            Divider()

            if showDeleteConfirmation {
                HStack(spacing: 10) {
                    Text("Remove this key from KeySpend?")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { showDeleteConfirmation = false }
                        .buttonStyle(.borderless)
                    Button("Remove", action: remove)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.red.opacity(0.08))
                Divider()
            }

            if let existing {
                UsageDetails(state: model.coordinator.state(for: existing), level: displayLevel)
                Divider()
            }

            VStack(alignment: .leading, spacing: 10) {
                if isNew {
                    firstStepHint
                }
                if isNew {
                    field("Provider") {
                        Picker("Provider", selection: $kind) {
                            ForEach(AdapterKind.keyed, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                    }
                }
                field("Name") {
                    TextField(kind == .litellm ? "Work" : kind.label, text: $name)
                }
                if kind == .litellm {
                // Always shown and never pre-filled: each person enters the
                // server address for their key.
                field("Server address") {
                    TextField("https://gateway.example.com", text: $baseURL)
                        .textContentType(.URL)

                }
                field("Show on home screen") {
                    Picker("Show on home screen", selection: $displayLevel) {
                        ForEach(DisplayLevel.allCases, id: \.self) { level in
                            Text(level.label).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                }

                field("API key") { keyField }

                testConnectionRow

                if let error {
                    Text(error)
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                }

            }
            .padding(12)

            if isFirstRun {
                Divider()
                SubscriptionsSection(model: model)
            }

            Divider()
            HStack {
                Text("Kept in this Mac's Keychain. Sent only to \(kind == .litellm ? "your server" : kind.label).")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if isFirstRun {
                    Button("Quit") { NSApplication.shared.terminate(nil) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onChange(of: name) { rememberDraft() }
        .onChange(of: kind) { rememberDraft() }
        .onChange(of: baseURL) { rememberDraft() }
        .onChange(of: apiKey) { rememberDraft() }
        .onChange(of: displayLevel) { _, level in
            rememberDraft()
            applyLevelNow(level)
        }
    }

    /// One sentence on where the key comes from.
    private var firstStepHint: some View {
        Text(kind == .litellm ? "Paste an API key from your LiteLLM gateway."
             : "Paste an API key from your \(kind.label) account.")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            content()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
        }
    }

    private func back() {
        model.editorDraft = nil
        model.go(model.editorOrigin)
    }

    private func save() {
        let typedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // A service has an obvious name; a gateway doesn't.
        let trimmedName = typedName.isEmpty && kind != .litellm ? kind.label : typedName
        let displayLevel = kind == .litellm ? displayLevel : .key
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            error = "Give this key a name."
            return
        }
        if isNew && trimmedKey.isEmpty {
            error = "Paste your API key."
            return
        }
        // Names and addresses are saved in a plain file.
        let typedKey = trimmedKey.isEmpty ? savedKey ?? "" : trimmedKey
        guard !KeyField.containsKey(trimmedName, typedKey: typedKey),
              kind != .litellm || !KeyField.containsKey(baseURL, typedKey: typedKey)
        else {
            error = Self.misplacedKey
            return
        }

        let provider: Provider
        switch target {
        case .new:
            provider = Provider(displayName: trimmedName, baseURL: kind == .litellm ? baseURL : "", adapter: kind,
                                displayLevel: displayLevel)
        case .existing(let existing):
            provider = Provider(id: existing.id, displayName: trimmedName, baseURL: baseURL, adapter: kind,
                                displayLevel: displayLevel)
        }
        do {
            _ = try provider.validatedBaseURL()
        } catch let providerError as ProviderError {
            error = providerError.displayMessage
            return
        } catch {
            self.error = ProviderError.badBaseURL.displayMessage
            return
        }

        // The Keychain write can block for seconds (or on an access prompt),
        // so it runs off the main thread while the panel shows "Saving…".
        error = nil
        isSaving = true
        let inputs = testInputs
        Task {
            // Before a key goes to a new address, ask it without the key.
            let isNewAddress = kind == .litellm && testedReading?.inputs != inputs && unconfirmedAddress != baseURL
                && !(existing.map { Self.sameServer($0.baseURL, provider.baseURL) } ?? false)
            if isNewAddress, let url = try? provider.validatedBaseURL(),
               await !LiteLLMAdapter.isGateway(url, session: UsageCoordinator.leanSession) {
                isSaving = false
                unconfirmedAddress = baseURL
                error = "Couldn't confirm a LiteLLM server at this address. Check it, or click Save again to use it anyway."
                return
            }
            if !trimmedKey.isEmpty {
                if let problem = await duplicateProblem(for: trimmedKey) {
                    isSaving = false
                    // Shown once, on the check line (where the automatic
                    // check may already be saying the same thing).
                    error = nil
                    test = .failed(problem)
                    return
                }
                let saved = await Task.detached {
                    (try? KeychainStore.save(trimmedKey, for: provider.id)) != nil
                }.value
                guard saved else {
                    isSaving = false
                    error = "The key couldn't be saved to your Keychain."
                    return
                }
                model.coordinator.invalidateKey(for: provider.id)
            }
            // A new server address means the old numbers belong to a
            // different server: drop them rather than show or project them.
            if let existing, !Self.sameServer(existing.baseURL, provider.baseURL) {
                model.coordinator.resetReadings(for: provider.id)
            }
            if isNew { model.settings.add(provider) } else { model.settings.update(provider) }
            model.editorDraft = nil
            isSaving = false
            // Only navigate if the user is still on this form; if they went
            // elsewhere during "Saving…", don't yank them back.
            if model.route == .editor(target) { model.go(.usage) }
            // Just tested with these exact inputs: show that result instead
            // of repeating the same multi-second lookup.
            if let tested = testedReading, tested.inputs == inputs,
               Date().timeIntervalSince(tested.reading.fetchedAt) < 120 {
                model.coordinator.seed(tested.reading, for: provider.id)
            } else {
                await model.refresh(provider, force: true)
            }
        }
    }

    private func remove() {
        guard case .existing(let provider) = target else { return }
        model.settings.remove(id: provider.id)
        model.coordinator.remove(id: provider.id)
        model.editorDraft = nil
        model.go(model.hasProviders ? model.editorOrigin : .usage)
    }
}

/// Everything the compact row leaves out: every budget the gateway reported,
/// which one binds, caveats and the full error text.
private struct UsageDetails: View {
    let state: ProviderState
    let level: DisplayLevel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reading = state.lastReading {
                // Only the budget that actually limits this key; the others
                // (key, team) are noise once this one is known.
                let shown = reading.shown(level)  // the chosen budget, like the home row
                if let binding = shown {
                    HStack(alignment: .firstTextBaseline) {
                        Text(binding.scope.label)
                            .font(.system(size: 11, weight: .semibold))
                        Text("On home screen")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: .capsule)
                        Spacer()
                        Text(amounts(binding))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                // The other limits that also apply, quieter: e.g. the key's own
                // cap under "Your budget", or your budget under the key cap.
                ForEach(reading.otherLimits(besides: shown)) { other in
                    if let limit = other.limit {
                        HStack(alignment: .firstTextBaseline) {
                            Text(other.scope.label)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Formatting.dollars(other.spent)) of \(Formatting.dollars(limit))"
                                 + " (\(Formatting.dollars(other.remaining ?? 0)) left)")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let balance = reading.balance {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Balance").font(.system(size: 11, weight: .semibold))
                        Spacer()
                        Text("\(Formatting.money(balance.amount, balance.currency)) left")
                            .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if let period = shown?.namedPeriod, shown?.resetsAt == nil {
                    note("Resets \(period)")
                } else if let binding = shown {
                    note(Formatting.resetDescription(binding.resetsAt, estimated: binding.resetIsEstimate))
                }
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    VStack(alignment: .leading, spacing: 6) {
                        note("Updated \(Formatting.age(since: reading.fetchedAt, now: context.date))")
                    }
                }
                if reading.viewIsPartial, let reason = reading.partialReason {
                    note(reason, icon: "eye.trianglebadge.exclamationmark")
                }
            } else {
                note("No usage read yet.")
            }
            switch state {
            case .failed(let error, _): note(error.displayMessage, icon: "exclamationmark.circle")
            case .blocked(let reading, _, let scope):
                if reading?.accountRoomBehindKeyCap != nil, let keyCap = reading?.binding?.limit {
                    note("This key's own limit (\(Formatting.dollars(keyCap))) is used up, so requests with this key "
                         + "are refused. Raise it on your gateway, or use another key.",
                         icon: "exclamationmark.circle")
                } else {
                    note("\(scope.label) is exhausted. AI requests will fail until it resets or is raised.", icon: "exclamationmark.circle")
                }
            default: EmptyView()
            }
        }
        .padding(12)
    }

    private func amounts(_ c: BudgetConstraint) -> String {
        guard let limit = c.limit else { return "\(Formatting.dollars(c.spent)) used · no limit" }
        return "\(Formatting.dollars(c.spent)) of \(Formatting.dollars(limit))"
    }

    private func note(_ text: String, icon: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 8)) }
            Text(text)
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}
