import SwiftUI

struct EditTunnelView: View {
    @Environment(\.dismiss) private var dismiss

    let tunnel: Tunnel
    /// Called after the changes are applied to `tunnel`; true when its relay address changed.
    let onSave: (_ addressChanged: Bool) -> Void

    @State private var name: String
    @State private var port: String
    @State private var startsAutomatically: Bool
    @State private var usesLocalHTTPS: Bool
    @State private var routes: [RouteDraft]
    @State private var subdomain: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(tunnel: Tunnel, onSave: @escaping (_ addressChanged: Bool) -> Void) {
        self.tunnel = tunnel
        self.onSave = onSave
        _name = State(initialValue: tunnel.name)
        _port = State(initialValue: String(tunnel.localPort))
        _startsAutomatically = State(initialValue: tunnel.startsAutomatically)
        _usesLocalHTTPS = State(initialValue: tunnel.usesLocalHTTPS)
        _routes = State(initialValue: tunnel.routes.map(RouteDraft.init))
        _subdomain = State(initialValue: tunnel.relayName ?? "")
    }

    private var normalizedSubdomain: String {
        subdomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var addressChanged: Bool {
        tunnel.provider == .relay && normalizedSubdomain != tunnel.relayName
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var portNumber: Int? {
        guard let value = Int(port), (1...65_535).contains(value) else { return nil }
        return value
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && portNumber != nil && routes.allSatisfy(\.isValid) && !isSaving
            && (!addressChanged || RelayManager.isValidName(normalizedSubdomain))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Edit Tunnel")
                    .font(.title2.weight(.semibold))
                Text(tunnel.name)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)

            Divider()

            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("API"))
                    TextField("Local Port", text: $port, prompt: Text("8000"))
                    LocalHTTPSToggle(isOn: $usesLocalHTTPS)
                    switch tunnel.provider {
                    case .quick:
                        LabeledContent("Address") {
                            Text("Quick Tunnel (trycloudflare.com)")
                                .foregroundStyle(.secondary)
                        }
                    case .relay:
                        LabeledContent {
                            HStack(spacing: 4) {
                                TextField("Subdomain", text: $subdomain, prompt: Text("api"))
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                Text(".\(tunnel.domain)")
                                    .foregroundStyle(.secondary)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("Subdomain")
                                HelpPopover("Your permanent address on the relay. Changing it reserves the new name, frees the old one and restarts the tunnel if it's running.")
                            }
                        }
                    }
                } footer: {
                    Group {
                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        } else if addressChanged && !RelayManager.isValidName(normalizedSubdomain) {
                            Text("Use lowercase letters, numbers and hyphens.")
                                .foregroundStyle(.secondary)
                        } else if addressChanged {
                            Text("The old address stops working, and the tunnel restarts if it's running.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Requests that match no route go to \(usesLocalHTTPS ? "https" : "http")://localhost:\(portNumber.map(String.init) ?? port).")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                RoutesSection(
                    routes: $routes,
                    note: "The longest matching path wins. Changes apply immediately, even while the tunnel is running."
                )
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Toggle("Auto-start", isOn: $startsAutomatically)
                HelpPopover("Start this tunnel automatically when Tunnelz opens.")
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if isSaving {
                    ProgressView().controlSize(.small)
                }
                Button("Save") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(16)
        }
        .frame(width: 540, height: 520)
        .onChange(of: subdomain) { errorMessage = nil }
    }

    private func save() async {
        guard canSave, let portNumber else { return }

        let oldName = tunnel.relayName
        let changesAddress = addressChanged
        if changesAddress {
            isSaving = true
            defer { isSaving = false }
            do {
                // Reserve first: if the name is taken, nothing changes and the old address keeps working.
                try await RelayManager().reserveName(normalizedSubdomain)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
            tunnel.relayName = normalizedSubdomain
        }

        tunnel.name = trimmedName
        tunnel.localPort = portNumber
        tunnel.startsAutomatically = startsAutomatically
        tunnel.usesLocalHTTPS = usesLocalHTTPS
        tunnel.routes = routes.compactMap(\.route)

        onSave(changesAddress)
        dismiss()

        if changesAddress, let oldName {
            let domain = tunnel.domain
            Task {
                // Free the old address like removing the tunnel does: drop its share, then the name.
                let relay = RelayManager()
                try? await relay.deleteStaleShares(name: oldName, domain: domain)
                try? await relay.releaseName(oldName)
            }
        }
    }
}

/// Shared by the add and edit forms.
struct LocalHTTPSToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 4) {
                Text("Local HTTPS")
                HelpPopover("Connect to the local app over HTTPS, for dev servers that only accept TLS (mkcert, `next dev --experimental-https`). Self-signed certificates are accepted, since the connection never leaves this Mac.")
            }
        }
    }
}

/// Path routes shared by the add and edit forms.
struct RoutesSection: View {
    @Binding var routes: [RouteDraft]
    let note: String

    var body: some View {
        Section {
            ForEach($routes) { $route in
                RouteRow(route: $route) {
                    routes.removeAll { $0.id == route.id }
                }
            }
            Button("Add Route", systemImage: "plus") {
                routes.append(RouteDraft())
            }
            .buttonStyle(.borderless)
        } header: {
            HStack(spacing: 4) {
                Text("Routes")
                HelpPopover("Send a path to a different local port, e.g. **/api → 8000** while everything else goes to the tunnel's port. The longest matching path wins.\n\n**Strip** removes the path before forwarding: /api/users reaches your app as /users.\n\nThe **record** button turns request capture on or off for that route, handy for noisy paths like health checks or websockets.")
            }
        } footer: {
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Editable form of a `TunnelRoute`, with the port kept as text while typing.
struct RouteDraft: Identifiable {
    var id = UUID()
    var path = ""
    var port = ""
    var stripsPrefix = false
    var capturesRequests = true

    init() {}

    init(_ route: TunnelRoute) {
        id = route.id
        path = route.pathPrefix
        port = String(route.port)
        stripsPrefix = route.stripsPrefix
        capturesRequests = route.capturesRequests
    }

    var portNumber: Int? {
        guard let value = Int(port), (1...65_535).contains(value) else { return nil }
        return value
    }

    var isValid: Bool {
        !path.trimmingCharacters(in: .whitespaces).isEmpty && portNumber != nil
    }

    var route: TunnelRoute? {
        guard isValid, let portNumber else { return nil }
        return TunnelRoute(
            id: id,
            pathPrefix: TunnelRoute.normalizedPrefix(path),
            port: portNumber,
            stripsPrefix: stripsPrefix,
            capturesRequests: capturesRequests
        )
    }
}

private struct RouteRow: View {
    @Binding var route: RouteDraft
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Path", text: $route.path, prompt: Text("/api"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
            TextField("Port", text: $route.port, prompt: Text("8000"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
            Toggle("Strip", isOn: $route.stripsPrefix)
                .toggleStyle(.checkbox)
                .help("Remove the path prefix before forwarding (/api/users → /users)")
            Toggle(isOn: $route.capturesRequests) {
                Image(systemName: route.capturesRequests ? "record.circle" : "record.circle.fill")
            }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .foregroundStyle(route.capturesRequests ? Color.green : Color.secondary)
            .help(route.capturesRequests ? "Capturing requests on this route" : "Not capturing requests on this route")
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove route")
        }
    }
}
