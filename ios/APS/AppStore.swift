import Combine
import Foundation
import Network
import UIKit

enum Screen: String, CaseIterable { case overview, connect, activity, settings, diagnostics }
enum InfoTopic: String { case risk, background, route, theme, about }
enum SheetRoute: Identifiable, Equatable {
    case consent(String, Int), stop, port(ProxyKind), share(ProxyKind), information(InfoTopic), export
    var id: String { String(describing: self) }
}

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var preferences: Preferences
    @Published private(set) var session = SessionSnapshot()
    @Published private(set) var addresses: [LocalAddress] = []
    @Published private(set) var selectedAddress: String?
    @Published var page: Screen = .overview
    @Published var selectedTab: Screen = .overview
    @Published var sheet: SheetRoute?
    @Published var protocolChoice: ProxyKind = .http
    @Published var clientChoice = 0
    @Published var logQuery = ""
    @Published var logFilter: EventLevel?
    @Published var toast: String?
    @Published private(set) var foreground = true
    private(set) var networkRevision = 0
    private var backPage: Screen = .overview
    private var lastRevision = 0
    private var pending: Phase?
    private let engine: ProxyEngine
    private let defaults: UserDefaults
    private let readAddresses: () -> [LocalAddress]
    private var monitor: NWPathMonitor?
    private var toastTask: Task<Void, Never>?
    private var wifiGateways: Set<String> = []
    private var approvedAddresses: [LocalAddress]?
    @Published private var reconnectUntil: ContinuousClock.Instant?
    private var reconnectTask: Task<Void, Never>?
    var waitingForLAN: Bool { reconnectUntil != nil }
    private var fixture = false
    static let preferencesKey = "aps.ios.preferences.v1"

    init(defaults: UserDefaults = .standard, monitorNetwork: Bool = true, engine: ProxyEngine = ProxyEngine(),
         readAddresses: @escaping () -> [LocalAddress] = LocalNetwork.addresses) {
        self.defaults = defaults
        self.engine = engine
        self.readAddresses = readAddresses
        if let data = defaults.data(forKey: Self.preferencesKey),
           let saved = try? JSONDecoder().decode(Preferences.self, from: data), saved.valid {
            preferences = saved
        } else { preferences = Preferences() }
        engine.observe { [weak self] state in
            Task { @MainActor in self?.receive(state) }
        }
        if monitorNetwork {
            refreshNetwork()
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                Task { @MainActor in self?.refreshPath(path) }
            }
            self.monitor = monitor
            monitor.start(queue: DispatchQueue(label: "aps.path.monitor"))
        }
    }
    deinit { monitor?.cancel(); toastTask?.cancel(); reconnectTask?.cancel() }
    var host: String? {
        if waitingForLAN { return nil }
        return addresses.contains(where: { $0.host == selectedAddress }) ? selectedAddress : addresses.first?.host
    }
    var filteredEvents: [SessionEvent] {
        session.events.reversed().filter {
            (logFilter == nil || $0.level == logFilter) && (logQuery.isEmpty || $0.text.localizedCaseInsensitiveContains(logQuery))
        }
    }
    func navigate(_ target: Screen) {
        if [.overview, .connect, .activity].contains(target) { selectedTab = target; backPage = target }
        else { backPage = page }
        page = target
    }
    func back() {
        page = backPage == .diagnostics ? selectedTab : backPage
        backPage = selectedTab
    }
    func power() {
        guard !session.phase.busy else { return }
        if waitingForLAN { stop() }
        else if session.phase == .running { sheet = .stop }
        else if session.phase == .failed, let kind = session.failedListener { sheet = .port(kind) }
        else { requestConsent() }
    }
    func requestConsent() {
        refreshNetwork()
        guard preferences.hasProtocol else { navigate(.settings); note("请先选用至少一种协议"); return }
        guard let host = host else { navigate(.diagnostics); note("未发现局域网地址"); return }
        sheet = .consent(host, networkRevision)
    }
    func confirmStart(host: String, revision: Int) {
        guard foreground, !session.phase.busy, preferences.hasProtocol, preferences.valid,
              self.host == host, networkRevision == revision else {
            sheet = nil; note("网络或配置已改变，请重新确认后启动"); return
        }
        selectedAddress = host
        approvedAddresses = addresses
        startListeners()
    }
    private func startListeners() {
        guard let approvedAddresses else { return }
        sheet = nil; pending = .starting; session.phase = .starting
        engine.start(preferences, localHosts: Set(approvedAddresses.map(\.host)))
    }
    func stop() {
        approvedAddresses = nil
        cancelReconnect()
        stopListeners()
    }
    private func stopListeners() {
        sheet = nil
        guard session.phase != .stopped && session.phase != .stopping else { return }
        pending = .stopping; session.phase = .stopping; updateIdleTimer()
        engine.stop()
    }
    @discardableResult
    func save(_ kind: ProxyKind, text: String, enabled: Bool) -> Bool {
        let other = preferences.port(kind == .http ? .socks5 : .http)
        guard Preferences.portError(text, other: other) == nil,
              let port = Int(text), !session.phase.busy else { return false }
        let wasRunning = session.phase == .running
        let wasFailed = session.phase == .failed
        preferences = preferences.editing(kind, port: port, enabled: enabled)
        if !wasRunning || !preferences.hasProtocol {
            approvedAddresses = nil
            cancelReconnect()
        }
        persist(); sheet = nil
        if wasFailed && session.failedListener == kind { session.failedListener = nil }
        if wasRunning {
            pending = preferences.hasProtocol ? .starting : .stopping
            session.phase = pending!
            engine.reconfigure(preferences, localHosts: Set((approvedAddresses ?? addresses).map(\.host)))
        } else if wasFailed, preferences.hasProtocol { requestConsent() }
        else { note("配置已保存，下次启动时生效") }
        return true
    }
    func setReduceMotion(_ enabled: Bool) { preferences.reduceMotion = enabled; persist() }
    func setKeepAwake(_ enabled: Bool) { preferences.keepAwake = enabled; persist(); updateIdleTimer() }
    func selectAddress(_ address: String) {
        guard addresses.contains(where: { $0.host == address }), selectedAddress != address else { return }
        selectedAddress = address; networkRevision += 1; invalidateSharing()
        note("连接地址已更新，请同步修改客户端")
    }
    private func refreshPath(_ path: NWPath) {
        // The default route is the phone's uplink. Cellular and VPN changes need not affect LAN clients.
        let routers = path.gateways.compactMap { endpoint -> String? in
            guard path.usesInterfaceType(.wifi), case .hostPort(.ipv4(let ip), _) = endpoint,
                  ip.interface == nil || ip.interface?.type == .wifi else { return nil }
            return ip.rawValue.map(String.init).joined(separator: ".")
        }
        refreshNetwork(observedWiFiGateways: Set(routers))
    }
    func refreshNetwork() {
        if let monitor { refreshPath(monitor.currentPath) }
        else { refreshNetwork(observedWiFiGateways: []) }
    }
    func refreshNetwork(observedWiFiGateways: Set<String>) {
        guard !fixture else { return }
        let next = readAddresses()
        let known = approvedAddresses ?? addresses
        let newInterfaceOrIP = next.contains { !known.contains($0) }
        let routerChanged = !observedWiFiGateways.isEmpty && !wifiGateways.isEmpty && observedWiFiGateways != wifiGateways
        if !observedWiFiGateways.isEmpty {
            wifiGateways = observedWiFiGateways
        } else if newInterfaceOrIP {
            wifiGateways = []
        }
        if next != addresses || routerChanged {
            addresses = next
            if approvedAddresses == nil || newInterfaceOrIP || routerChanged {
                if !next.contains(where: { $0.host == selectedAddress }) { selectedAddress = next.first?.host }
            }
            networkRevision += 1; invalidateSharing()
        }
        guard approvedAddresses != nil else { return }
        if routerChanged || newInterfaceOrIP {
            stop(); note("接入的局域网已改变，请重新确认后启动。")
        } else if let reconnectUntil, .now >= reconnectUntil {
            stop(); note("原局域网未及时恢复，请重新启动代理。")
        } else if !next.contains(where: { $0.host == selectedAddress }) {
            waitForLAN()
        } else {
            cancelReconnect()
            resumeIfStopped()
        }
    }
    private func waitForLAN() {
        guard !waitingForLAN else { return }
        reconnectUntil = .now.advanced(by: .seconds(15))
        stopListeners()
        reconnectTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                self?.refreshNetwork()
            }
        }
    }
    private func cancelReconnect() {
        guard waitingForLAN else { return }
        reconnectTask?.cancel(); reconnectTask = nil; reconnectUntil = nil
    }
    private func invalidateSharing() {
        switch sheet { case .consent, .share: sheet = nil; default: break }
    }
    func setForeground(_ active: Bool, background: Bool) {
        foreground = active; updateIdleTimer()
        if background {
            stopListeners()
        } else if active { refreshNetwork() }
    }
    private func resumeIfStopped() {
        guard foreground, session.phase == .stopped, !waitingForLAN, approvedAddresses != nil,
              addresses.contains(where: { $0.host == selectedAddress }) else { return }
        startListeners()
    }
    func copy(_ value: String) { UIPasteboard.general.string = value; note("已复制") }
    func note(_ text: String) {
        toastTask?.cancel(); toast = text
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
    func exportText() -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        return "APS / SIGNAL — current session\nReview network details before sharing.\n\n" + session.events.map {
            "\(formatter.string(from: $0.time)) [\($0.level.rawValue)] \($0.text)"
        }.joined(separator: "\n")
    }
    private func receive(_ state: SessionSnapshot) {
        guard !fixture, state.revision > lastRevision else { return }
        lastRevision = state.revision
        if pending == .starting && state.phase == .stopped { return }
        if pending == .stopping && state.phase != .stopped { return }
        pending = nil; session = state; updateIdleTimer()
        if state.phase == .failed { approvedAddresses = nil; cancelReconnect() }
        resumeIfStopped()
    }
    private func persist() {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: Self.preferencesKey)
    }
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = foreground && session.phase == .running && preferences.keepAwake
    }

    #if DEBUG && targetEnvironment(simulator)
    func useFixture(_ name: String) {
        fixture = true; preferences.reduceMotion = name != "motion"
        addresses = name == "no-address" ? [] : [LocalAddress(host: "192.0.2.10", interface: "fixture")]
        selectedAddress = addresses.first?.host
        if name == "running" || name == "motion" {
            session.phase = .running; session.configuration = preferences; session.elapsed = 754
            session.active = 6; session.total = 134; session.received = 147849216; session.sent = 15099494
            session.receiveRate = 1280000; session.sendRate = 124000
            var samples: [TrafficSample] = []
            for index in 0..<60 {
                let received: Int64 = Int64(index % 13) * 74000 + 200000
                let sent: Int64 = Int64(index % 7) * 9000 + 14000
                samples.append(TrafficSample(uptime: TimeInterval(index), received: received, sent: sent))
            }
            session.samples = samples
            session.log(.info, "本地监听自检通过 · HTTP / SOCKS5")
        } else if name == "failed" {
            let message = "SOCKS5 :\(preferences.socksPort) 端口已被占用"
            session.phase = .failed; session.failedListener = .socks5
            session.error = message; session.log(.error, message)
        }
    }
    #endif
}
