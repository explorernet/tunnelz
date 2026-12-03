import ServiceManagement
import SwiftUI

struct SettingsView: View {
    private enum Pane: Hashable { case general, relay, cloudflare, agents, users, about }
    @State private var selection: Pane = .general
    @AppStorage(RelayManager.adminTokenKey) private var adminToken = ""

    var body: some View {
        // Same structure as System Settings: fixed sidebar, grouped form on the right.
        NavigationSplitView {
            List(selection: $selection) {
                paneLabel("General", systemImage: "gearshape.fill", color: .gray)
                    .tag(Pane.general)
                paneLabel("Relay", systemImage: "point.3.connected.trianglepath.dotted", color: .purple)
                    .tag(Pane.relay)
                paneLabel("Cloudflare", systemImage: "cloud.fill", color: .orange)
                    .tag(Pane.cloudflare)
                paneLabel("Agents", systemImage: "sparkles", color: .teal)
                    .tag(Pane.agents)
                if !adminToken.isEmpty {
                    paneLabel("Users", systemImage: "person.2.fill", color: .indigo)
                        .tag(Pane.users)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button { selection = .about } label: {
                    paneLabel("About", systemImage: "info.circle.fill", color: .gray)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            selection == .about ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(200)
        } detail: {
            Group {
                switch selection {
                case .general:
                    GeneralSettingsView()
                case .cloudflare:
                    CloudflaredSettingsView()
                case .agents:
                    AgentsSettingsView()
                case .about:
                    AboutSettingsView()
                case .users where !adminToken.isEmpty:
                    RelayUsersView()
                default:
                    RelaySettingsView()
                }
            }
            .navigationTitle(title)
        }
        .frame(minWidth: 720, minHeight: 500)
        .onChange(of: adminToken) {
            if adminToken.isEmpty && selection == .users { selection = .relay }
        }
    }

    private var title: String {
        switch selection {
        case .general: "General"
        case .relay: "Relay"
        case .users: "Users"
        case .cloudflare: "Cloudflare"
        case .agents: "Agents"
        case .about: "About"
        }
    }

    private func paneLabel(_ title: String, systemImage: String, color: Color) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

private struct GeneralSettingsView: View {
    @AppStorage(AppSettings.maxRequestBodyMBKey) private var maxRequestBodyMB = AppSettings.defaultMaxRequestBodyMB
    @AppStorage(AppSettings.maxCapturedBodyKBKey) private var maxCapturedBodyKB = AppSettings.defaultMaxCapturedBodyKB
    @AppStorage(AppSettings.requestHistoryLimitKey) private var requestHistoryLimit = AppSettings.defaultRequestHistoryLimit
    @AppStorage(AppSettings.redactsSensitiveHeadersKey) private var redactsSensitiveHeaders = AppSettings.defaultRedactsSensitiveHeaders
    // Read from the system, not stored: the user can also change it in System Settings › Login Items.
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginItemError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Open at Login", isOn: $opensAtLogin)
                    .onChange(of: opensAtLogin) { _, enabled in
                        let service = SMAppService.mainApp
                        guard enabled != (service.status == .enabled) else { return }
                        do {
                            try enabled ? service.register() : service.unregister()
                            loginItemError = nil
                        } catch {
                            loginItemError = error.localizedDescription
                            opensAtLogin = service.status == .enabled
                        }
                    }
            } header: {
                Text("Startup")
            } footer: {
                if let loginItemError {
                    Text(loginItemError).foregroundStyle(.red)
                }
            }

            Section {
                Picker("Maximum Request Size", selection: $maxRequestBodyMB) {
                    ForEach([10, 50, 100, 500, 1_024], id: \.self) { value in
                        Text(value >= 1_024 ? "\(value / 1_024) GB" : "\(value) MB").tag(value)
                    }
                }
            } header: {
                Text("Proxy")
            } footer: {
                Text("Larger uploads are refused with 413. Your tunnels are public, so this keeps anyone from filling this Mac's memory.")
            }

            Section {
                Picker("Requests Kept per Tunnel", selection: $requestHistoryLimit) {
                    ForEach([100, 500, 1_000, 5_000, 10_000], id: \.self) { value in
                        Text(value.formatted()).tag(value)
                    }
                }
                Picker("Body Size Kept", selection: $maxCapturedBodyKB) {
                    ForEach([64, 256, 1_024, 5_120, 10_240], id: \.self) { value in
                        Text(value >= 1_024 ? "\(value / 1_024) MB" : "\(value) KB").tag(value)
                    }
                }
            } header: {
                Text("History")
            } footer: {
                Text("Older requests are deleted as new ones arrive; saved requests are always kept. Longer bodies are cut off in the inspector but reach your app in full.")
            }

            Section {
                Toggle("Hide Credentials in History", isOn: $redactsSensitiveHeaders)
            } header: {
                Text("Privacy")
            } footer: {
                Text("Authorization, Cookie, Set-Cookie and X-Api-Key values are masked before being stored. Replaying those requests will not include them.")
            }

        }
        .formStyle(.grouped)
    }
}

private struct AgentsSettingsView: View {
    @AppStorage(MCPService.enabledKey) private var mcpEnabled = false
    @AppStorage("mcp.selectedClient") private var selectedClient = "Claude Code"
    /// Logos from Simple Icons (CC0), drawn as templates so they follow the text color.
    private static let icons = ["Claude Code": "Claude", "Codex": "OpenAI", "Cursor": "Cursor", "Other": "MCP"]
    private let mcp = MCPService.shared

    var body: some View {
        Form {
            Section {
                Toggle("Enable MCP Server", isOn: $mcpEnabled)
                    .onChange(of: mcpEnabled) { mcp.apply() }
                if mcpEnabled && mcp.isRunning {
                    let snippets = MCPService.setupSnippets
                    let snippet = snippets.first { $0.client == selectedClient } ?? snippets[0]
                    HStack(spacing: 6) {
                        ForEach(snippets, id: \.client) { item in
                            let isSelected = item.client == snippet.client
                            Button { selectedClient = item.client } label: {
                                Label {
                                    Text(item.client)
                                } icon: {
                                    Image(Self.icons[item.client] ?? "MCP")
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 14, height: 14)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    isSelected ? AnyShapeStyle(.tint.opacity(0.18)) : AnyShapeStyle(.quaternary.opacity(0.5)),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(snippet.hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(alignment: .top, spacing: 8) {
                            Text(snippet.text)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button { Pasteboard.copy(snippet.text) } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy")
                        }
                        .padding(10)
                        .background(JSONCodeView.editorBackground, in: RoundedRectangle(cornerRadius: 7))
                        .overlay { RoundedRectangle(cornerRadius: 7).stroke(.separator) }
                    }
                }
            } header: {
                HStack(spacing: 4) {
                    Text("MCP Server")
                    HelpPopover("Lets AI agents on this Mac (Claude Code, Codex, Cursor…) use Tunnelz through MCP: list tunnels, read captured requests, start, stop and create tunnels, and replay requests.\n\nIt listens only on 127.0.0.1 and requires the token in the command. Anyone with the token can read your request history.")
                }
            } footer: {
                if let error = mcp.errorMessage {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text("Restart the agent after adding Tunnelz so it picks up the new tools.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct AboutSettingsView: View {
    private static let repositoryURL = URL(string: "https://github.com/explorernet/tunnelz")!

    private var version: String {
        let info = Bundle.main.infoDictionary
        return info?["CFBundleShortVersionString"] as? String ?? "?"
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 4) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                    Text("Tunnelz")
                        .font(.title2.bold())
                    Text(version)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("© \(Date.now.formatted(.dateTime.year())) Explorer Software Ltda.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }

            Section {
                Label("No analytics, no tracking, no account.", systemImage: "hand.raised.fill")
            } header: {
                Text("Privacy")
            } footer: {
                Text("Tunnelz collects nothing. Captured requests and settings stay on this Mac. The only connections it makes on its own are update checks to GitHub, and those send no data about you.")
            }

            Section("Links") {
                Link(destination: Self.repositoryURL) {
                    LabeledContent {
                        Image(systemName: "arrow.up.right")
                    } label: {
                        Label {
                            Text("GitHub")
                        } icon: {
                            Image("GitHub")
                                .resizable()
                                .frame(width: 16, height: 16)
                        }
                    }
                }
                .foregroundStyle(.primary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct CloudflaredSettingsView: View {
    @State private var cloudflared = CloudflaredManager()

    var body: some View {
        Form {
            Section {
                LabeledContent("Installation") {
                    HStack(spacing: 10) {
                        installationStatus
                        installationButton
                    }
                }

                if case let .failure(message) = cloudflared.status {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if case let .installed(path, _) = cloudflared.status {
                    LabeledContent("Location") {
                        Text(path)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                if case let .installed(_, version) = cloudflared.status {
                    LabeledContent("Version") {
                        HStack(spacing: 10) {
                            Text(version)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            UpdateControl(
                                availableUpdate: cloudflared.availableUpdate,
                                isUpdating: cloudflared.isUpdating,
                                didCheck: cloudflared.didCheckForUpdates
                            ) {
                                Task { await cloudflared.update() }
                            }
                        }
                    }
                }

                if let error = cloudflared.updateError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Environment")
            } footer: {
                Text("Quick Tunnels give each tunnel a temporary trycloudflare.com address that changes on every start. No Cloudflare account needed.")
            }

            if !hidesInstallSteps {
                Section {
                    installStep(
                        "With Homebrew",
                        detail: "Recommended: updates come with brew upgrade. Install Homebrew from brew.sh if you don't have it.",
                        command: "brew install cloudflared"
                    )
                    installStep(
                        "Without Homebrew",
                        detail: "Downloads the official binary to /usr/local/bin, where Tunnelz looks for it. Asks for your password.",
                        command: Self.manualInstallCommand
                    )
                    HStack {
                        Link("Cloudflare's download page", destination: URL(string: "https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/")!)
                        Spacer()
                        Button("Check Again") { Task { await cloudflared.checkInstallation() } }
                            .disabled(cloudflared.status == .checking || cloudflared.status == .installing)
                    }
                    .font(.callout)
                } header: {
                    Text("Install Manually")
                } footer: {
                    Text("Run one of these in Terminal, then click Check Again.")
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await cloudflared.checkInstallation()
            await cloudflared.checkForUpdates()
        }
    }

    @ViewBuilder
    private var installationStatus: some View {
        switch cloudflared.status {
        case .checking:
            ProgressView().controlSize(.small)
        case .installed:
            Label("Installed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .missing:
            Label("Not Installed", systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .installing:
            Label("Installing", systemImage: "arrow.down.circle")
                .foregroundStyle(.secondary)
        case .failure:
            Label("Check Failed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    private var hidesInstallSteps: Bool {
        if case .installed = cloudflared.status { return true }
        return cloudflared.status == .checking
    }

    @ViewBuilder
    private var installationButton: some View {
        switch cloudflared.status {
        case .missing:
            Button("Install with Homebrew") { Task { await cloudflared.install() } }
                .buttonStyle(.borderedProminent)
        case .failure:
            Button("Retry") { Task { await cloudflared.install() } }
        default:
            EmptyView()
        }
    }

    private static var manualInstallCommand: String {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "amd64"
        #endif
        return "curl -fsSL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-\(architecture).tgz | tar xz && sudo mkdir -p /usr/local/bin && sudo mv cloudflared /usr/local/bin/"
    }

    private func installStep(_ title: String, detail: String, command: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 8) {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { Pasteboard.copy(command) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy command")
            }
            .padding(10)
            .background(JSONCodeView.editorBackground, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).stroke(.separator) }
        }
        .padding(.vertical, 2)
    }
}

private struct RelaySettingsView: View {
    @State private var relay = RelayManager()
    @AppStorage(RelayManager.domainKey) private var domain = ""
    @AppStorage(RelayManager.accountTokenKey) private var accountToken = ""
    @AppStorage(RelayManager.adminTokenKey) private var adminToken = ""
    @State private var isConnected = false
    @State private var isConnecting = false
    @State private var connectionError: String?

    private var canConnect: Bool {
        RelayManager.apiURL(forDomain: domain) != nil
            && !accountToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && relay.status != .missing
            && !isConnecting
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Installation") {
                    HStack(spacing: 10) {
                        installationStatus
                        installationButton
                    }
                }

                if case let .installed(_, version) = relay.status {
                    LabeledContent("Version") {
                        HStack(spacing: 10) {
                            Text(version)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            UpdateControl(
                                availableUpdate: relay.availableUpdate,
                                isUpdating: relay.isUpdating,
                                didCheck: relay.didCheckForUpdates
                            ) {
                                Task { await relay.update() }
                            }
                        }
                    }
                }

                if let error = relay.updateError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if case let .failure(message) = relay.status {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Environment")
            } footer: {
                Text("Permanent public addresses for your apps. Updates stay on version \(RelayManager.supportedMajorVersion).x to match the server and are verified before installing; running tunnels use the new version after a restart.")
            }

            Section("Server") {
                TextField("Domain", text: $domain, prompt: Text("tunnels.example.com"))
                    .onSubmit { domain = RelayManager.normalizedDomain(domain) }
                SecureField("Access Token", text: $accountToken, prompt: Text("Provided by your admin"))

                if let apiURL = RelayManager.apiURL(forDomain: domain) {
                    LabeledContent("API") {
                        Text(apiURL.absoluteString)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                }

                LabeledContent("This Mac") {
                    HStack(spacing: 10) {
                        connectionStatus
                        connectionButton
                    }
                }

                if let connectionError {
                    Label(connectionError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Section {
                SecureField("Admin Token", text: $adminToken, prompt: Text("Optional"))
            } header: {
                Text("Developer")
            } footer: {
                Text("Lets this Mac add and remove relay users.")
            }
        }
        .formStyle(.grouped)
        .task {
            await relay.checkInstallation()
            await relay.checkForUpdates()
        }
        .onAppear { refreshConnection() }
        .onChange(of: domain) { refreshConnection() }
        .onDisappear { domain = RelayManager.normalizedDomain(domain) }
    }

    @ViewBuilder
    private var connectionStatus: some View {
        if isConnecting {
            ProgressView().controlSize(.small)
        } else if isConnected {
            Label("Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            Label("Not Connected", systemImage: "circle")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var connectionButton: some View {
        if isConnected {
            Button("Disconnect", role: .destructive) {
                Task { await run { try await relay.disconnect() } }
            }
            .disabled(isConnecting)
        } else {
            Button("Connect") {
                domain = RelayManager.normalizedDomain(domain)
                let token = accountToken.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await run { try await relay.connect(domain: domain, accountToken: token) } }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canConnect)
        }
    }

    private func refreshConnection() {
        isConnected = RelayManager.isConnected(domain: domain)
    }

    private func run(_ action: () async throws -> Void) async {
        isConnecting = true
        connectionError = nil
        defer {
            isConnecting = false
            refreshConnection()
        }
        do {
            try await action()
        } catch {
            connectionError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var installationButton: some View {
        switch relay.status {
        case .missing:
            Button("Install") { Task { await relay.install() } }
                .buttonStyle(.borderedProminent)
        case .failure:
            Button("Retry") { Task { await relay.install() } }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var installationStatus: some View {
        switch relay.status {
        case .checking:
            ProgressView().controlSize(.small)
        case .installed:
            Label("Installed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .missing:
            Label("Not Installed", systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Installing…")
            }
            .foregroundStyle(.secondary)
        case .failure:
            Label("Install Failed", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

/// "Update to X" when a newer version exists, "Up to date" once a check found none.
private struct UpdateControl: View {
    let availableUpdate: SemanticVersion?
    let isUpdating: Bool
    let didCheck: Bool
    let onUpdate: () -> Void

    var body: some View {
        if isUpdating {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Updating…")
            }
            .foregroundStyle(.secondary)
        } else if let availableUpdate {
            Button("Update to \(availableUpdate)", action: onUpdate)
                .buttonStyle(.borderedProminent)
        } else if didCheck {
            Label("Up to date", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}
