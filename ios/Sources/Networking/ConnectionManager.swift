import Foundation
import UIKit
import Combine

/// Owns the PC address, worker identity and Keychain token. Pairing and
/// connection tests go through here; the worker engine uses the resulting
/// `APIClient`.
@MainActor
final class ConnectionManager: ObservableObject {
    @Published private(set) var baseURL: URL?
    @Published private(set) var serverName: String = ""
    @Published private(set) var workerId: String?
    @Published private(set) var workerName: String
    @Published private(set) var serverInfo: ServerInfo?
    @Published private(set) var phase: ConnectionPhase = .disconnected
    @Published private(set) var authMessage: String = "Not paired"
    @Published private(set) var lastError: String?
    @Published private(set) var isPairing = false
    @Published private(set) var isTesting = false

    private let secrets: SecretStore
    private let defaults: UserDefaults
    private(set) var client: APIClient?

    static let protocolVersion = 1

    init(
        secrets: SecretStore = KeychainSecretStore(),
        defaults: UserDefaults = .standard
    ) {
        self.secrets = secrets
        self.defaults = defaults
        self.workerName = defaults.string(forKey: Keys.workerName) ?? UIDevice.current.name
        loadPersisted()
    }

    var isPaired: Bool {
        baseURL != nil && workerId != nil && (secrets.string(for: Keys.token)?.isEmpty == false)
    }

    var addressText: String {
        serverAddressLabel(baseURL)
    }

    var workerToken: String? {
        secrets.string(for: Keys.token)
    }

    func requireClient() throws -> APIClient {
        guard let client else {
            throw JobFailure(code: "NOT_PAIRED", message: "This iPhone is not paired with a PC yet.", retryable: false)
        }
        return client
    }

    // MARK: - Pairing

    /// Pair with a PC using a six-digit code created by `python -m rendernode pair`.
    @discardableResult
    func pair(address: URL, code: String, workerName: String? = nil) async -> Bool {
        let cleanedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanedCode.count == 6, cleanedCode.allSatisfy({ $0.isNumber }) else {
            lastError = "Enter the six-digit pairing code shown on the PC."
            return false
        }
        let chosenName = (workerName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? workerName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : self.workerName)
        isPairing = true
        lastError = nil
        phase = .connecting
        authMessage = "Pairing…"
        defer { isPairing = false }

        let unauthenticated = APIClient(baseURL: address, token: nil)
        do {
            _ = try await unauthenticated.health()
            let response = try await unauthenticated.pair(
                code: cleanedCode,
                workerName: chosenName,
                model: CapabilitiesService.deviceModelIdentifier(),
                osVersion: UIDevice.current.systemVersion,
                appVersion: CapabilitiesService.appVersion(),
                protocolVersion: ConnectionManager.protocolVersion
            )
            // Persist only after the server has minted the worker identity.
            secrets.set(response.token, for: Keys.token)
            defaults.set(response.workerId, forKey: Keys.workerId)
            defaults.set(address.absoluteString, forKey: Keys.serverURL)
            defaults.set(response.server.name, forKey: Keys.serverName)
            defaults.set(chosenName, forKey: Keys.workerName)

            self.baseURL = address
            self.workerId = response.workerId
            self.workerName = chosenName
            self.serverName = response.server.name
            self.serverInfo = response.server
            self.client = APIClient(baseURL: address, token: response.token)
            self.phase = .connecting
            self.authMessage = "Paired · token stored"
            self.lastError = nil
            return true
        } catch let error as APIError {
            lastError = Self.friendlyPairingMessage(error)
            phase = .disconnected
            authMessage = "Not paired"
            return false
        } catch {
            lastError = error.localizedDescription
            phase = .disconnected
            authMessage = "Not paired"
            return false
        }
    }

    private static func friendlyPairingMessage(_ error: APIError) -> String {
        switch error {
        case .transport:
            return "Could not reach the PC. Check that the server is running, both devices are on the same Wi-Fi, and the address is correct."
        case .http(let status, let code, let message):
            if code == "INVALID_PAIR_CODE" || code == "INVALID_PAIRING_CODE" {
                return "That pairing code is invalid or has expired. Create a new code on the PC and try again."
            }
            if status == 429 {
                return "Too many pairing attempts from this phone. Wait a minute and try again."
            }
            if code == "LAN_ONLY" {
                return "Pairing is accepted only from the local network."
            }
            if code == "PROTOCOL_MISMATCH" {
                return "This app and the PC server use different protocol versions. Update both."
            }
            return "\(message) (\(code))"
        default:
            return error.localizedDescription
        }
    }

    // MARK: - Connection testing

    @discardableResult
    func testConnection() async -> Bool {
        guard let client else {
            lastError = "Pair with a PC before testing the connection."
            return false
        }
        isTesting = true
        phase = .connecting
        authMessage = "Checking server…"
        defer { isTesting = false }
        do {
            _ = try await client.health()
            let me = try await client.workerMe()
            if let workerId, me.worker.id != workerId {
                phase = .authFailed("This token belongs to a different worker identity.")
                authMessage = "Authentication mismatch"
                lastError = "The PC returned a different worker identity. Pair again."
                return false
            }
            serverInfo = me.server
            serverName = me.server.name
            if let url = baseURL { defaults.set(url.absoluteString, forKey: Keys.serverURL) }
            defaults.set(me.server.name, forKey: Keys.serverName)
            phase = me.worker.online ? .connected : .connecting
            authMessage = "Paired · token accepted"
            lastError = nil
            return true
        } catch let error as APIError {
            if error.statusCode == 401 || error.statusCode == 403 {
                phase = .authFailed(error.message)
                authMessage = "Token rejected"
                lastError = "The PC no longer accepts this worker token. Pair again."
            } else {
                phase = .disconnected
                authMessage = "Paired · server unreachable"
                lastError = error.localizedDescription
            }
            return false
        } catch {
            phase = .disconnected
            authMessage = "Paired · server unreachable"
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - State updates from the worker engine

    func markConnected(server: ServerInfo? = nil) {
        if let server {
            serverInfo = server
            serverName = server.name
        }
        phase = .connected
        authMessage = "Paired · token accepted"
        lastError = nil
    }

    func markDisconnected(_ message: String) {
        if isPaired {
            phase = .disconnected
            authMessage = "Paired · server unreachable"
        } else {
            phase = .disconnected
            authMessage = "Not paired"
        }
        lastError = message
    }

    func markAuthFailed(_ message: String) {
        phase = .authFailed(message)
        authMessage = "Token rejected"
        lastError = message
    }

    func updateServerInfo(_ info: ServerInfo) {
        serverInfo = info
        serverName = info.name
    }

    func updateWorkerName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        workerName = trimmed
        defaults.set(trimmed, forKey: Keys.workerName)
    }

    // MARK: - Forget

    func forgetServer() {
        secrets.set(nil, for: Keys.token)
        for key in [Keys.workerId, Keys.serverURL, Keys.serverName] {
            defaults.removeObject(forKey: key)
        }
        baseURL = nil
        workerId = nil
        serverName = ""
        serverInfo = nil
        client = nil
        phase = .disconnected
        authMessage = "Not paired"
        lastError = nil
    }

    // MARK: - Persistence

    private func loadPersisted() {
        let urlString = defaults.string(forKey: Keys.serverURL)
        let storedWorkerId = defaults.string(forKey: Keys.workerId)
        let storedName = defaults.string(forKey: Keys.serverName) ?? ""
        let token = secrets.string(for: Keys.token)
        guard let urlString, let url = URL(string: urlString),
              let storedWorkerId, let token, !token.isEmpty else {
            phase = .disconnected
            authMessage = "Not paired"
            return
        }
        baseURL = url
        workerId = storedWorkerId
        serverName = storedName
        client = APIClient(baseURL: url, token: token)
        phase = .connecting
        authMessage = "Paired · not checked yet"
    }

    private enum Keys {
        static let token = "rendernode.worker.token"
        static let workerId = "rendernode.worker.id"
        static let serverURL = "rendernode.server.url"
        static let serverName = "rendernode.server.name"
        static let workerName = "rendernode.worker.name"
    }
}
