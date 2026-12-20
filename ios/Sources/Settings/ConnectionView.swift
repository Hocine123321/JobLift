import SwiftUI

struct ConnectionView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var engine: WorkerEngine
    @StateObject private var discovery = DiscoveryService()

    @State private var address: String = ""
    @State private var code: String = ""
    @State private var workerName: String = ""
    @State private var message: String?
    @State private var errorMessage: String?
    @State private var showForgetAlert = false
    @State private var nameSaved = false

    private enum Field: Hashable {
        case address
        case code
    }

    @FocusState private var focusedField: Field?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    PageHeader(
                        title: "Connection",
                        subtitle: "Pair this iPhone with the computer running RenderNode."
                    )

                    signalSection
                    if connection.isPaired {
                        workerSection
                    }
                    discoverySection
                    pairingSection
                    noteSection
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 30)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Theme.background)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
            .sensoryFeedback(.success, trigger: connection.isPaired)
            .onAppear {
                address = connection.baseURL?.absoluteString ?? address
                workerName = connection.workerName
                discovery.start()
            }
            .onDisappear { discovery.stop() }
            .onChange(of: discovery.servers) { _, servers in
                if address.isEmpty, let first = servers.first {
                    address = first.url.absoluteString
                }
            }
            .alert("Forget this PC?", isPresented: $showForgetAlert) {
                Button("Cancel", role: .cancel) {}
                Button("Forget", role: .destructive) {
                    connection.forgetServer()
                    engine.setManualPause(false)
                    message = nil
                }
            } message: {
                Text("The worker token is removed from the Keychain. You will need a new pairing code to reconnect.")
            }
        }
    }

    private var signalSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            SignalPathView(
                connected: connection.phase == .connected,
                phoneLabel: connection.workerName,
                serverLabel: connection.serverName.isEmpty ? "No computer" : connection.serverName,
                address: connection.isPaired ? connection.addressText : "not paired"
            )
            .padding(.vertical, 4)

            HStack {
                StatusPill(text: connection.phase.title, color: phaseColor)
                Spacer()
                Text(connection.authMessage)
                    .font(Theme.sans(11))
                    .foregroundStyle(connection.isPaired ? Theme.textSecondary : Theme.textTertiary)
            }

            if let error = connection.lastError ?? errorMessage {
                Text(error)
                    .font(Theme.sans(12))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message {
                Text(message)
                    .font(Theme.sans(12))
                    .foregroundStyle(Theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 2)
    }

    private var workerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "This worker", trailing: connection.workerToken == nil ? "No token" : "Token in Keychain")
            VStack(spacing: 0) {
                Hairline()
                HStack(spacing: 8) {
                    TextField("Name this iPhone", text: $workerName)
                        .font(Theme.sans(14))
                        .foregroundStyle(Theme.textPrimary)
                        .textInputAutocapitalization(.words)
                        .padding(.vertical, 11)
                    Button("Save") {
                        connection.updateWorkerName(workerName)
                        engine.reconnectNow()
                        nameSaved = true
                    }
                    .font(Theme.sans(12, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
                }
                Hairline()
                KeyValueRow(key: "Worker ID", value: connection.workerId.map { String($0.prefix(14)) } ?? "—")
                    .padding(.vertical, 10)
                Hairline()
                KeyValueRow(key: "Protocol", value: connection.serverInfo.map { "\($0.protocolVersion) with server \($0.version)" } ?? "—")
                    .padding(.vertical, 10)
                Hairline()
                if nameSaved {
                    Text("Name saved. The PC sees it on the next registration.")
                        .font(Theme.sans(10))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.vertical, 8)
                }
                HStack(spacing: 10) {
                    Button {
                        Task {
                            let ok = await connection.testConnection()
                            message = ok ? "Connection test passed. The PC accepted this token." : nil
                            if ok { engine.reconnectNow() }
                        }
                    } label: {
                        if connection.isTesting {
                            ProgressView().tint(Theme.textPrimary)
                        } else {
                            Text("Test connection")
                        }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(connection.isTesting)

                    Button("Forget") { showForgetAlert = true }
                        .buttonStyle(SecondaryButtonStyle(tint: Theme.danger))
                }
                .padding(.top, 10)
            }
        }
    }

    private var discoverySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(text: "Nearby computers")
                if discovery.isBrowsing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Theme.textSecondary)
                }
            }
            Hairline()
            if discovery.servers.isEmpty {
                Text(discovery.statusMessage)
                    .font(Theme.sans(12))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.vertical, 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(discovery.servers) { server in
                        Button {
                            address = server.url.absoluteString
                            message = "Selected \(server.name). Enter the pairing code."
                        } label: {
                            HStack(spacing: 11) {
                                Image(systemName: "desktopcomputer")
                                    .font(.system(size: 15, weight: .light))
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 30, height: 30)
                                    .background(Theme.surfaceRaised)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server.name)
                                        .font(Theme.sans(13, weight: .medium))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("\(server.addressLabel) over \(server.source)")
                                        .font(Theme.sans(10))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                Spacer()
                                Text("Use")
                                    .font(Theme.sans(11, weight: .medium))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) { Hairline() }
                    }
                }
            }
            HStack(spacing: 10) {
                Button("Search again") {
                    discovery.clear()
                    discovery.start()
                }
                .buttonStyle(SecondaryButtonStyle())
                Button("Stop") { discovery.stop() }
                    .buttonStyle(SecondaryButtonStyle(tint: Theme.textSecondary))
            }
        }
    }

    private var pairingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: connection.isPaired ? "Pair another computer" : "Pair a computer")
            VStack(alignment: .leading, spacing: 8) {
                Text("Address")
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textSecondary)
                TextField("192.168.1.20:8765", text: $address)
                    .font(Theme.mono(13))
                    .foregroundStyle(Theme.textPrimary)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .address)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .code }
                    .padding(13)
                    .background(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
                Text("Use the address printed by python -m rendernode serve, or pick a nearby computer above.")
                    .font(Theme.sans(10))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Pairing code")
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.textSecondary)
                TextField("000000", text: $code)
                    .font(Theme.mono(24, weight: .medium))
                    .tracking(7)
                    .foregroundStyle(Theme.textPrimary)
                    .keyboardType(.numberPad)
                    .focused($focusedField, equals: .code)
                    .padding(13)
                    .background(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
                    .onChange(of: code) { _, value in
                        code = String(value.filter(\.isNumber).prefix(6))
                    }
            }
            Button {
                pair()
            } label: {
                if connection.isPairing {
                    ProgressView().tint(Theme.onAccent)
                } else {
                    Label("Pair with computer", systemImage: "link")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(connection.isPairing || address.trimmingCharacters(in: .whitespaces).isEmpty || code.count != 6)
        }
    }

    private var noteSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("How pairing works")
                .font(Theme.sans(12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            Text("Run python -m rendernode pair on the PC, then enter the six-digit code here. Codes are single-use, expire after ten minutes, and are accepted only from the local network. After pairing, the worker token stays in the iOS Keychain.")
                .font(Theme.sans(11))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var phaseColor: Color {
        switch connection.phase {
        case .connected: return Theme.accent
        case .connecting: return Theme.info
        case .disconnected: return Theme.textTertiary
        case .authFailed: return Theme.danger
        }
    }

    private func pair() {
        errorMessage = nil
        message = nil
        guard let url = normalizeServerAddress(address) else {
            errorMessage = "Enter a valid address such as 192.168.1.20:8765."
            return
        }
        Task {
            let ok = await connection.pair(address: url, code: code, workerName: workerName)
            if ok {
                code = ""
                focusedField = nil
                message = "Paired. Waiting for the worker to register."
                address = url.absoluteString
                engine.reconnectNow()
                discovery.stop()
            } else {
                errorMessage = connection.lastError
            }
        }
    }
}
