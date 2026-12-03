import SwiftUI

/// Accounts in the relay organization, managed with the admin token.
struct RelayUsersView: View {
    @State private var relay = RelayManager()
    @AppStorage(RelayManager.domainKey) private var domain = ""
    @AppStorage(RelayManager.adminTokenKey) private var adminToken = ""

    @State private var members: [RelayMember] = []
    @State private var isAdding = false
    @State private var pendingRemoval: RelayMember?
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var admin: RelayAdmin {
        RelayAdmin(relay: relay, domain: domain, adminToken: adminToken)
    }

    var body: some View {
        Form {
            Section {
                if members.isEmpty {
                    Text(isLoading ? "Loading users…" : "No users yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(members) { member in
                        UserRow(member: member, admin: admin) {
                            pendingRemoval = member
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Users")
                    Spacer()
                    if isLoading {
                        ProgressView().controlSize(.small)
                    }
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await refresh() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(isLoading)
                    .help("Refresh")
                    Button("Add User", systemImage: "plus") {
                        isAdding = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(isLoading)
                    .help("Add User")
                }
            } footer: {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else {
                    Text("People who can create relay tunnels. New users receive a setup link to connect their Mac.")
                }
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
        .sheet(isPresented: $isAdding) {
            AddRelayUserSheet { email, password in
                let token = try await admin.createUser(email: email, password: password)
                await refresh()
                return token
            }
        }
        .confirmationDialog(
            "Remove \(pendingRemoval?.email ?? "")?",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            presenting: pendingRemoval
        ) { member in
            Button("Remove User", role: .destructive) {
                Task { await remove(member) }
            }
        } message: { _ in
            Text("The account and all of its tunnels and reserved addresses are deleted from the server.")
        }
    }

    private func refresh() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            members = try await admin.listMembers()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func remove(_ member: RelayMember) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await admin.removeUser(email: member.email)
            members.removeAll { $0.email == member.email }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct UserRow: View {
    let member: RelayMember
    let admin: RelayAdmin
    let onRemove: () -> Void

    @State private var isExpanded = false
    @State private var overview: RelayUserOverview?
    @State private var errorMessage: String?
    @State private var confirmsReset = false
    @State private var pendingRelease: PendingRelease?
    @State private var isReleasing = false

    private enum PendingRelease: Identifiable {
        case machine(RelayUserOverview.Machine)
        case share(RelayUserOverview.Machine.Share, environmentID: String)

        var id: String {
            switch self {
            case let .machine(machine): machine.id
            case let .share(share, _): share.id
            }
        }

        var title: String {
            switch self {
            case let .machine(machine): "Disconnect \(machine.environment.description)?"
            case let .share(share, _): "Stop \(share.frontendEndpoints?.first ?? share.shareToken)?"
            }
        }
    }
    @State private var newPassword: String?

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            details
        } label: {
            header
        }
        .task(id: isExpanded) {
            guard isExpanded else { return }
            await load()
        }
        .confirmationDialog(
            pendingRelease?.title ?? "",
            isPresented: Binding(get: { pendingRelease != nil }, set: { if !$0 { pendingRelease = nil } }),
            presenting: pendingRelease
        ) { release in
            Button("Confirm", role: .destructive) {
                Task { await perform(release) }
            }
        } message: { release in
            switch release {
            case .machine:
                Text("All of this Mac's tunnels stop and it must be connected again with a setup link. Their reserved addresses are kept. The first time, this resets their web console password.")
            case .share:
                Text("The address stays reserved, so they can start it again. The first time, this resets their web console password.")
            }
        }
        .confirmationDialog("Reset the password of \(member.email)?", isPresented: $confirmsReset) {
            Button("Reset Password", role: .destructive) { Task { await resetPassword() } }
        } message: {
            Text("A new password is generated. Their Macs stay connected: the app signs in with the access token, not the password.")
        }
        .alert(
            "New Password",
            isPresented: Binding(get: { newPassword != nil }, set: { if !$0 { newPassword = nil } }),
            presenting: newPassword
        ) { password in
            Button("Copy") { Pasteboard.copy(password) }
            Button("Done", role: .cancel) {}
        } message: { password in
            Text("Send it to \(member.email). It is shown only once.\n\n\(password)")
        }
    }

    private func perform(_ release: PendingRelease) async {
        isReleasing = true
        defer { isReleasing = false }
        do {
            switch release {
            case let .machine(machine):
                try await admin.releaseEnvironment(email: member.email, environmentID: machine.environment.zId)
            case let .share(share, environmentID):
                try await admin.releaseShare(email: member.email, environmentID: environmentID, shareToken: share.shareToken)
            }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func resetPassword() async {
        let password = RelayAdmin.generatePassword()
        do {
            try await admin.resetPassword(email: member.email, password: password)
            newPassword = password
        } catch {
            isExpanded = true
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private var details: some View {
        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        } else if let overview {
            let machines = overview.environments ?? []
            if machines.isEmpty {
                Text("No Macs connected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(machines) { machine in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(.secondary)
                        Text(machine.environment.description)
                        Text(machine.environment.address)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("since \(date(machine.environment.createdAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Disconnect") { pendingRelease = .machine(machine) }
                            .controlSize(.small)
                            .disabled(isReleasing)
                    }
                    let shares = machine.shares ?? []
                    if shares.isEmpty {
                        Text("No tunnels")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 24)
                    }
                    ForEach(shares) { share in
                        HStack(spacing: 6) {
                            Circle().fill(.green).frame(width: 6, height: 6)
                            Text(share.frontendEndpoints?.joined(separator: ", ") ?? share.shareToken)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                            if let target = share.target {
                                Text("→ \(target)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(date(share.createdAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                pendingRelease = .share(share, environmentID: machine.environment.zId)
                            } label: {
                                Image(systemName: "stop.circle")
                            }
                            .buttonStyle(.borderless)
                            .disabled(isReleasing)
                            .help("Stop this tunnel")
                        }
                        .padding(.leading, 24)
                    }
                }
                .padding(.vertical, 2)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func load() async {
        do {
            overview = try await admin.overview(email: member.email)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The server reports milliseconds since 1970.
    private func date(_ milliseconds: Double) -> String {
        Date(timeIntervalSince1970: milliseconds / 1_000).formatted(date: .abbreviated, time: .shortened)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text(member.email)
            if member.isAdmin {
                Text("Admin")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.purple.opacity(0.15), in: Capsule())
            }
            Spacer()
            Button { confirmsReset = true } label: {
                Image(systemName: "key")
            }
            .buttonStyle(.borderless)
            .help("Reset password")
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove user")
        }
        .padding(.vertical, 4)
    }
}

private struct AddRelayUserSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onCreate: (String, String) async throws -> String

    @AppStorage(RelayManager.domainKey) private var domain = ""

    @State private var email = ""
    @State private var password = RelayAdmin.generatePassword()
    @State private var isCreating = false
    @State private var errorMessage: String?
    @State private var created: (email: String, token: String)?

    private var trimmedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var canCreate: Bool {
        trimmedEmail.contains("@") && password.count >= 8 && !isCreating
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(created == nil ? "Add User" : "User Created")
                .font(.title2.weight(.semibold))

            if let created {
                Text("Send this link to \(created.email). Opening it on their Mac sets up the relay. It is shown only once.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let link = RelayManager.connectLink(domain: domain, token: created.token) {
                    copyRow("Setup Link", value: link.absoluteString)
                }
                copyRow("Access Token", value: created.token)

                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }} else {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Email").font(.headline)
                    TextField("name@company.com", text: $email)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                }

                VStack(alignment: .leading, spacing: 7) {
                    Text("Password").font(.headline)
                    HStack {
                        TextField("Password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.large)
                            .font(.system(.body, design: .monospaced))
                        Button {
                            password = RelayAdmin.generatePassword()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .help("Generate a new password")
                    }
                    Text("Only needed to sign in to the web console. The app uses the access token.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button {
                        Task { await create() }
                    } label: {
                        if isCreating {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Create User")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func copyRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            HStack {
                Text(value)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Copy") { Pasteboard.copy(value) }
            }
            .padding(10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func create() async {
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }

        do {
            created = (trimmedEmail, try await onCreate(trimmedEmail, password))
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
