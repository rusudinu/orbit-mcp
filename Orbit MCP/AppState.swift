//
//  AppState.swift
//  Orbit MCP
//

import Foundation
import Network
import EventKit
import SwiftUI
import Combine

@MainActor
final class AppState: ObservableObject {
    enum ServerStatus: Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    enum AccessStatus {
        case unknown
        case requesting
        case granted
        case writeOnly
        case denied
        case restricted
    }

    @Published var serverStatus: ServerStatus = .stopped
    @Published var remindersAccess: AccessStatus = .unknown
    @Published var calendarAccess: AccessStatus = .unknown
    /// 0 means "let the OS pick a free port".
    @AppStorage("orbit.mcp.preferredPort") var preferredPort: Int = 0
    /// The port the server is actually listening on. Persisted so the user's
    /// pasted client config keeps working between launches.
    @AppStorage("orbit.mcp.lastPort") var lastPort: Int = 0
    @AppStorage("orbit.mcp.autoStart") var autoStart: Bool = false

    /// Per-service tool exposure switches. Mutating these updates the live
    /// `serviceFlags` so the running server immediately stops listing/handling
    /// tools for the disabled service — no restart required.
    @Published var remindersEnabled: Bool {
        didSet {
            UserDefaults.standard.set(remindersEnabled, forKey: Self.remindersEnabledKey)
            syncServiceFlags()
        }
    }
    @Published var calendarEnabled: Bool {
        didSet {
            UserDefaults.standard.set(calendarEnabled, forKey: Self.calendarEnabledKey)
            syncServiceFlags()
        }
    }
    @Published var notesEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notesEnabled, forKey: Self.notesEnabledKey)
            syncServiceFlags()
        }
    }
    @Published var mailEnabled: Bool {
        didSet {
            UserDefaults.standard.set(mailEnabled, forKey: Self.mailEnabledKey)
            updateIndexer()
            syncServiceFlags()
        }
    }
    /// Sending mail is gated separately from the read tools and defaults off,
    /// since it sends messages out to other people.
    @Published var mailSendEnabled: Bool {
        didSet {
            UserDefaults.standard.set(mailSendEnabled, forKey: Self.mailSendEnabledKey)
            syncServiceFlags()
        }
    }
    @Published var timeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(timeEnabled, forKey: Self.timeEnabledKey)
            syncServiceFlags()
        }
    }
    /// When false, tools that mutate or delete existing user data are hidden
    /// from MCP clients and rejected if called. Additive operations (creating
    /// new items) and reversible toggles (completing reminders) remain available.
    @Published var allowDestructive: Bool {
        didSet {
            UserDefaults.standard.set(allowDestructive, forKey: Self.allowDestructiveKey)
            syncServiceFlags()
        }
    }

    /// Require a bearer token on every `/mcp` request. Defaults to on so
    /// the local endpoint isn't reachable by other local processes that
    /// happen to know the port. Users can turn this off if they want
    /// frictionless access from clients that don't support custom headers.
    @Published var requireBearerToken: Bool {
        didSet {
            UserDefaults.standard.set(requireBearerToken, forKey: Self.requireBearerTokenKey)
            syncServiceFlags()
        }
    }

    /// Bearer token used for `Authorization: Bearer <token>`. Generated on
    /// first launch and persisted across app restarts. Users can rotate it
    /// from the menu bar.
    @Published var bearerToken: String {
        didSet {
            UserDefaults.standard.set(bearerToken, forKey: Self.bearerTokenKey)
            syncServiceFlags()
        }
    }

    private static let remindersEnabledKey = "orbit.mcp.enable.reminders"
    private static let calendarEnabledKey = "orbit.mcp.enable.calendar"
    private static let notesEnabledKey = "orbit.mcp.enable.notes"
    private static let mailEnabledKey = "orbit.mcp.enable.mail"
    private static let mailSendEnabledKey = "orbit.mcp.enable.mailSend"
    private static let timeEnabledKey = "orbit.mcp.enable.time"
    private static let allowDestructiveKey = "orbit.mcp.allowDestructive"
    private static let requireBearerTokenKey = "orbit.mcp.requireBearerToken"
    private static let bearerTokenKey = "orbit.mcp.bearerToken"

    let reminders = RemindersService()
    let calendar = CalendarService()
    let notes = NotesService()
    let mail = MailService()
    private var mailWorker:Task<Void,Never>?
    @Published var indexNote="Off"
    @Published var indexEnabled = UserDefaults.standard.bool(forKey:"orbit.mail.index4") {
        didSet {
            UserDefaults.standard.set(indexEnabled,forKey:"orbit.mail.index4")
            updateIndexer()
        }
    }

    private func updateIndexer() {
        let prior=mailWorker
        prior?.cancel()
        indexNote = indexEnabled ? "Paused" : "Off"
        mailWorker=Task { @MainActor [weak self] in
            await prior?.value
            guard let self, !Task.isCancelled else {return}
            await self.mail.closeIndex()
            guard self.indexEnabled && self.mailEnabled && self.serverStatus.isRunning else {return}
            self.indexNote="Starting"
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds:5_000_000_000)
                    if NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.mail").isEmpty {
                        self.indexNote="Mail closed"
                        continue
                    }
                    let status=try await self.mail.syncStep()
                    if !Task.isCancelled {self.indexNote=status}
                } catch {
                    if Task.isCancelled {return}
                    self.indexNote="Retry pending"
                    try? await Task.sleep(nanoseconds:30_000_000_000)
                }
            }
        }
    }
    let serviceFlags = ServiceFlags()
    private var server: MCPHTTPServer?

    init() {
        let defaults = UserDefaults.standard
        // `register` provides defaults but does not persist; existing user
        // values still win and new installs default to enabled.
        defaults.register(defaults: [
            Self.remindersEnabledKey: true,
            Self.calendarEnabledKey: true,
            Self.notesEnabledKey: true,
            Self.mailEnabledKey: true,
            // Sending mail is opt-in.
            Self.mailSendEnabledKey: false,
            Self.timeEnabledKey: true,
            Self.allowDestructiveKey: true,
            Self.requireBearerTokenKey: true
        ])
        self.remindersEnabled = defaults.bool(forKey: Self.remindersEnabledKey)
        self.calendarEnabled = defaults.bool(forKey: Self.calendarEnabledKey)
        self.notesEnabled = defaults.bool(forKey: Self.notesEnabledKey)
        self.mailEnabled = defaults.bool(forKey: Self.mailEnabledKey)
        self.mailSendEnabled = defaults.bool(forKey: Self.mailSendEnabledKey)
        self.timeEnabled = defaults.bool(forKey: Self.timeEnabledKey)
        self.allowDestructive = defaults.bool(forKey: Self.allowDestructiveKey)
        self.requireBearerToken = defaults.bool(forKey: Self.requireBearerTokenKey)
        // Mint a token on first launch so the saved client config is
        // immediately usable. Subsequent launches reuse the stored token.
        if let stored = defaults.string(forKey: Self.bearerTokenKey), !stored.isEmpty {
            self.bearerToken = stored
        } else {
            let fresh = ServiceFlags.generateToken()
            defaults.set(fresh, forKey: Self.bearerTokenKey)
            self.bearerToken = fresh
        }
        self.serviceFlags.update(
            reminders: remindersEnabled,
            calendar: calendarEnabled,
            notes: notesEnabled,
            mail: mailEnabled,
            mailSend: mailSendEnabled,
            time: timeEnabled,
            allowDestructive: allowDestructive,
            requireBearerToken: requireBearerToken,
            bearerToken: bearerToken
        )
        Task { @MainActor in
            await self.bootstrap()
        }
    }

    private func syncServiceFlags() {
        serviceFlags.update(
            reminders: remindersEnabled,
            calendar: calendarEnabled,
            notes: notesEnabled,
            mail: mailEnabled,
            mailSend: mailSendEnabled,
            time: timeEnabled,
            allowDestructive: allowDestructive,
            requireBearerToken: requireBearerToken,
            bearerToken: bearerToken
        )
    }

    /// Replace the current bearer token with a freshly generated one. Existing
    /// clients will need their config updated.
    func regenerateBearerToken() {
        bearerToken = ServiceFlags.generateToken()
    }

    private func bootstrap() async {
        refreshAccessStatus()
        if autoStart {
            await startServer()
        }
        // Intentionally does NOT request Reminders/Calendar access here. We
        // never trigger a system permission prompt without first explaining,
        // in-app, what we access and why — the user grants from the menu bar
        // (see the "Grant" flow), which shows that rationale before macOS
        // shows its own dialog.
    }

    /// The port to display/copy to MCP clients. 0 while the server has not yet bound.
    var activePort: Int {
        if case .running(let p) = serverStatus { return Int(p) }
        return lastPort
    }

    var endpointURL: String {
        let p = activePort
        if p == 0 { return "http://127.0.0.1:…/mcp" }
        return "http://127.0.0.1:\(p)/mcp"
    }

    /// MCP `mcpServers` config snippet to paste into Claude Desktop, Cursor, etc.
    /// Includes the bearer token in the request headers when token auth is on
    /// so the snippet works the moment it's pasted into a client.
    var clientConfigJSON: String {
        let url = endpointURL
        if requireBearerToken, !bearerToken.isEmpty {
            return """
            {
              "mcpServers": {
                "orbit": {
                  "url": "\(url)",
                  "headers": {
                    "Authorization": "Bearer \(bearerToken)"
                  }
                }
              }
            }
            """
        }
        return """
        {
          "mcpServers": {
            "orbit": {
              "url": "\(url)"
            }
          }
        }
        """
    }

    func refreshAccessStatus() {
        remindersAccess = mapStatus(EKEventStore.authorizationStatus(for: .reminder))
        calendarAccess = mapStatus(EKEventStore.authorizationStatus(for: .event))
    }

    private func mapStatus(_ status: EKAuthorizationStatus) -> AccessStatus {
        switch status {
        case .notDetermined: return .unknown
        case .denied: return .denied
        case .restricted: return .restricted
        case .writeOnly: return .writeOnly
        case .fullAccess, .authorized: return .granted
        @unknown default: return .unknown
        }
    }

    func requestRemindersAccess() async {
        remindersAccess = .requesting
        let granted = await reminders.requestAccess()
        remindersAccess = granted ? .granted : .denied
    }

    func requestCalendarAccess() async {
        calendarAccess = .requesting
        let granted = await calendar.requestAccess()
        calendarAccess = granted ? .granted : .denied
    }

    func startServer() async {
        guard !serverStatus.isRunning, serverStatus != .starting else { return }
        serverStatus = .starting

        let attempts: [UInt16]
        if preferredPort == 0 {
            attempts = UInt16(exactly: lastPort).flatMap { $0 == 0 ? nil : [$0, 0] } ?? [0]
        } else if let fixed = UInt16(exactly: preferredPort) {
            attempts = [fixed]
        } else {
            serverStatus = .failed("Port must be between 0 and 65535")
            return
        }

        var lastError: Error?
        for candidate in attempts {
          for delay in [0, 60, 120, 240, 480, 800] {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
            let server = MCPHTTPServer(port: candidate, reminders: reminders, calendar: calendar, notes: notes, mail: mail, serviceFlags: serviceFlags)
            do {
                let bound = try await server.start()
                self.server = server
                self.lastPort = Int(bound)
                self.serverStatus = .running(port: bound)
                updateIndexer()
                return
            } catch {
                lastError = error
                await server.stop()
                guard candidate != 0, (error as? NWError) == .posix(.EADDRINUSE) else { break }
                lastError = NSError(domain: "Orbit", code: 48, userInfo: [NSLocalizedDescriptionKey: "Port \(candidate) is busy. Check other apps."])
            }
            }
        }
        self.server = nil
        self.serverStatus = .failed(lastError?.localizedDescription ?? "Could not start server")
    }

    func stopServer() async {
        guard serverStatus != .starting else { return }
        serverStatus = .starting
        updateIndexer()
        if let server {
            await server.stop()
        }
        server = nil
        serverStatus = .stopped
    }

    func restartServer() async {
        guard serverStatus.isRunning else { return }
        await stopServer()
        await startServer()
    }

    func quit() {
        Task {
            await stopServer()
            NSApp.terminate(nil)
        }
    }
}
