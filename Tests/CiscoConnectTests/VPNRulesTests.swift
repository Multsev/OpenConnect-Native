import XCTest
import AppKit
import SwiftUI
@testable import CiscoConnect

final class VPNRulesTests: XCTestCase {
    func testGatewayRejectsEmbeddedCredentialsAndPrivateParameters() {
        for url in ["https://u:p@example.test", "https://example.test/?key=fixture", "https://example.test/#value"] {
            XCTAssertNil(VPNProfile(gateway: url).safeGateway)
        }
        XCTAssertNotEqual(VPNProfile(gateway: "one.example.test", username: "fixture").credentialScope,
                          VPNProfile(gateway: "two.example.test", username: "fixture").credentialScope)
    }

    func testRoadFillsAndSlowsAsThroughputIncreases() {
        let empty = TrafficLane(bytesPerSecond: 0)
        let light = TrafficLane(bytesPerSecond: 128)
        let busy = TrafficLane(bytesPerSecond: 262144)
        let jam = TrafficLane(bytesPerSecond: 16777216)
        XCTAssertEqual(empty.count, 0)
        XCTAssertEqual(light.count, 1)
        XCTAssertGreaterThan(busy.count, light.count)
        XCTAssertEqual(jam.count, 16)
        XCTAssertGreaterThan(light.speed, busy.speed)
        XCTAssertGreaterThan(busy.speed, jam.speed)
        XCTAssertGreaterThan(jam.speed, 0)
    }

    func testTrafficHistoryUsesElapsedTimeAndResetsOnMissingOrDecreasingCounters() {
        func counters(_ rx: Int, _ tx: Int) -> VPNTrafficStats {
            VPNTrafficStats(propertyList: ["receivedBytes": rx, "transmittedBytes": tx])
        }
        var history = TrafficHistory()
        history.record(counters(200, 20), at: 1)
        XCTAssertNil(history.latest)
        history.record(counters(1400, 320), at: 3)
        XCTAssertEqual(history.latest, TrafficRate(id: 3, received: 600, transmitted: 150))
        history.record(counters(1400, 320), at: 4)
        XCTAssertEqual(history.latest, TrafficRate(id: 4, received: 0, transmitted: 0))
        history.record(counters(10, 0), at: 5)
        XCTAssertNil(history.latest)
        history.record(.empty, at: 6)
        history.record(counters(2000, 2000), at: 7)
        XCTAssertNil(history.latest)
    }

    func testReconnectBudgetSurvivesFlappingAndExpires() {
        let now = Date(timeIntervalSince1970: 10000)
        var policy = AutomaticReconnectPolicy()
        XCTAssertEqual(policy.reserve(now: now)?.delay, 15)
        policy = AutomaticReconnectPolicy(attempts: policy.attempts)
        XCTAssertEqual(policy.reserve(now: now)?.delay, 60)
        XCTAssertEqual(policy.reserve(now: now)?.delay, 180)
        XCTAssertNil(policy.reserve(now: now))
        XCTAssertEqual(policy.reserve(now: now.addingTimeInterval(1801))?.number, 1)
    }

    @MainActor
    func testAutomaticReconnectAfterExpirationRequestsOTPAndStopsOnRejection() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let tunnel = RecordingTunnelClient()
        tunnel.initialConnectionStatus = tunnel.status
        let passwords = MemoryPasswordStore(password: "secret")
        let service = VPNConnectionService(passwordStore: passwords, attemptGuard: RecordingAttemptGuard(), tunnel: tunnel)
        let model = AppModel(profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max")), passwordStore: passwords, connectionService: service, helperInstaller: PrivilegedHelperInstaller(), statusPollInterval: .milliseconds(10), reconnectDefaults: defaults, reconnectDelayScale: 0)
        model.automaticReconnectEnabled = true
        var otpWindows = 0
        model.onOTPRequired = { otpWindows += 1 }
        await model.toggleConnection()
        tunnel.status = TunnelStatus(state: .connected, message: "Connected", attemptID: tunnel.attemptID)
        let connected = await waitUntil { model.status.state == .connected }
        XCTAssertTrue(connected)
        tunnel.status = TunnelStatus(state: .sessionExpired, message: "Session expired", attemptID: tunnel.attemptID)
        let retried = await waitUntil { tunnel.connectionCount == 2 }
        XCTAssertTrue(retried)
        XCTAssertEqual(tunnel.disconnectionCount, 1)
        tunnel.status = TunnelStatus(state: .otpRequired, message: "OTP", attemptID: tunnel.attemptID)
        let prompted = await waitUntil { otpWindows == 1 }
        XCTAssertTrue(prompted)
        XCTAssertTrue(tunnel.submittedOTPs.isEmpty)
        tunnel.authenticationFailure = true
        let stopped = await waitUntil { model.reconnectMessage?.contains("остановлено") == true }
        XCTAssertTrue(stopped)
        XCTAssertEqual(tunnel.connectionCount, 2)
        XCTAssertTrue(model.reconnectMessage?.contains("Rejected") == true)
        _ = await model.disconnect()
    }

    @MainActor
    func testDisablingReconnectCancelsPendingAttempt() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let tunnel = RecordingTunnelClient()
        let passwords = MemoryPasswordStore(password: "secret")
        let service = VPNConnectionService(passwordStore: passwords, attemptGuard: RecordingAttemptGuard(), tunnel: tunnel)
        let model = AppModel(profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max")), passwordStore: passwords, connectionService: service, helperInstaller: PrivilegedHelperInstaller(), statusPollInterval: .milliseconds(10), reconnectDefaults: defaults)
        model.automaticReconnectEnabled = true
        await model.toggleConnection()
        tunnel.status = TunnelStatus(state: .connected, message: "Connected", attemptID: tunnel.attemptID)
        _ = await waitUntil { model.status.state == .connected }
        tunnel.status = TunnelStatus(state: .sessionExpired, message: "Expired", attemptID: tunnel.attemptID)
        let scheduled = await waitUntil { model.reconnectMessage != nil }
        XCTAssertTrue(scheduled)
        XCTAssertEqual(model.connectionButtonTitle, "Отменить переподключение")
        model.automaticReconnectEnabled = false
        XCTAssertNil(model.reconnectMessage)
        XCTAssertEqual(tunnel.connectionCount, 1)
        _ = await model.disconnect()
    }

    func testHelperAvailabilityWaiterRecoversFromLaunchRace() async throws {
        let waiter = HelperAvailabilityWaiter(attempts: 3, retryDelay: .zero)
        var pingCount = 0

        try await waiter.waitUntilAvailable {
            pingCount += 1
            if pingCount == 1 { throw VPNError.helperFailure("listener is starting") }
        }

        XCTAssertEqual(pingCount, 2)
    }

    func testHelperAvailabilityWaiterStopsAfterLimit() async {
        let waiter = HelperAvailabilityWaiter(attempts: 3, retryDelay: .zero)
        var pingCount = 0

        do {
            try await waiter.waitUntilAvailable {
                pingCount += 1
                throw VPNError.helperFailure("unavailable")
            }
            XCTFail("Expected the helper availability check to fail")
        } catch {
            XCTAssertEqual(pingCount, 3)
        }
    }

    func testProfileNormalizesGatewayAndValidatesPassword() {
        let profile = VPNProfile(gateway: " vpn.example.test/ ", group: " staff ", username: " max ")

        XCTAssertEqual(profile.normalized().gateway, "https://vpn.example.test")
        XCTAssertEqual(profile.normalized().group, "staff")
        XCTAssertEqual(profile.normalized().username, "max")
        XCTAssertEqual(profile.validationErrors(hasStoredPassword: false), ["Save the primary VPN password in Keychain."])
    }

    func testMenuBarAppearanceReflectsTunnelState() {
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .disconnected), .offline)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .connecting), .working)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .authenticating), .working)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .otpRequired), .working)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .disconnecting), .working)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .connected), .online)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .sessionExpired), .expired)
        XCTAssertEqual(MenuBarIconAppearance(tunnelState: .failed), .error)
    }

    func testProfileFieldsAreLockedThroughoutAnActiveConnection() {
        XCTAssertFalse(TunnelState.disconnected.locksProfileFields)
        XCTAssertTrue(TunnelState.connecting.locksProfileFields)
        XCTAssertTrue(TunnelState.authenticating.locksProfileFields)
        XCTAssertTrue(TunnelState.otpRequired.locksProfileFields)
        XCTAssertTrue(TunnelState.connected.locksProfileFields)
        XCTAssertTrue(TunnelState.disconnecting.locksProfileFields)
        XCTAssertFalse(TunnelState.sessionExpired.locksProfileFields)
        XCTAssertFalse(TunnelState.failed.locksProfileFields)
    }

    func testSessionPolicyFormatsServerLimitsAndWarningThreshold() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let expiration = now.addingTimeInterval(2 * 60 * 60 + 58 * 60 + 30)
        let policy = VPNSessionPolicy(expirationDate: expiration, idleTimeout: 30 * 60)

        XCTAssertEqual(policy.remainingDescription(at: now), "2 ч 58 мин")
        XCTAssertEqual(policy.idleTimeoutDescription, "30 мин")
        XCTAssertFalse(policy.isExpiringSoon(at: now))
        XCTAssertTrue(policy.isExpiringSoon(at: expiration.addingTimeInterval(-10 * 60)))
        XCTAssertTrue(policy.hasExpired(at: expiration))
    }

    func testNetworkInfoReadsAndNormalizesHelperPayload() {
        let info = VPNNetworkInfo(propertyList: [
            "available": true,
            "includedRoutes": ["10.0.0.0/8", " 10.0.0.0/8 ", ""],
            "excludedRoutes": ["192.168.0.0/16"],
            "domains": ["corp.example.test", " corp.example.test"],
            "dnsServers": ["10.1.0.53"],
            "nbnsServers": ["10.1.0.54"],
            "vpnAddresses": ["10.20.30.40"],
            "vpnNetmasks": ["255.255.255.0"],
            "proxyPAC": "https://proxy.example.test/pac",
            "mtu": 1390,
            "gatewayAddress": "203.0.113.8",
            "interfaceName": "utun7",
        ])

        XCTAssertTrue(info.usesSplitTunnel)
        XCTAssertEqual(info.includedRoutes, ["10.0.0.0/8"])
        XCTAssertEqual(info.excludedRoutes, ["192.168.0.0/16"])
        XCTAssertEqual(info.domains, ["corp.example.test"])
        XCTAssertEqual(info.dnsServers, ["10.1.0.53"])
        XCTAssertEqual(info.nbnsServers, ["10.1.0.54"])
        XCTAssertEqual(info.vpnAddresses, ["10.20.30.40"])
        XCTAssertEqual(info.vpnNetmasks, ["255.255.255.0"])
        XCTAssertEqual(info.proxyPAC, "https://proxy.example.test/pac")
        XCTAssertEqual(info.mtu, 1390)
        XCTAssertEqual(info.gatewayAddress, "203.0.113.8")
        XCTAssertEqual(info.interfaceName, "utun7")
    }

    func testConnectionDetailsReadOnlyWhitelistedDisplayFields() {
        let details = VPNConnectionDetails(propertyList: [
            "available": true,
            "transport": "DTLS",
            "cstpCipher": "AES-256-GCM",
            "dtlsCipher": "AES256-GCM-SHA384",
            "gatewayHost": "vpn.example.test",
            "gatewayAddress": "203.0.113.8",
            "gatewayPort": 443,
            "rekeySeconds": 3600,
            "rekeyMethod": "new-tunnel",
            "serverMessage": "Authorized access only",
        ])

        XCTAssertTrue(details.isAvailable)
        XCTAssertEqual(details.transport, .dtls)
        XCTAssertEqual(details.cipherDescription, "AES256-GCM-SHA384")
        XCTAssertEqual(details.endpointDescription, "203.0.113.8:443")
        XCTAssertEqual(details.rekeyDescription, "60 мин · new-tunnel")
        XCTAssertEqual(details.serverMessage, "Authorized access only")
    }

    func testTrafficStatsReadUnsignedHelperCounters() {
        let stats = VPNTrafficStats(propertyList: [
            "receivedBytes": NSNumber(value: UInt64(1_048_576)),
            "transmittedBytes": NSNumber(value: UInt64(524_288)),
            "receivedPackets": NSNumber(value: UInt64(120)),
            "transmittedPackets": NSNumber(value: UInt64(80)),
        ])

        XCTAssertTrue(stats.hasTraffic)
        XCTAssertEqual(stats.receivedBytes, 1_048_576)
        XCTAssertEqual(stats.transmittedBytes, 524_288)
        XCTAssertEqual(stats.receivedPackets, 120)
        XCTAssertEqual(stats.transmittedPackets, 80)
    }

    func testAuthenticationRequestKeepsOtpInChallengeField() throws {
        let request = try CiscoAuthenticationRequest(
            profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max"),
            password: "secret",
            otp: "123456",
            attemptID: UUID()
        )

        XCTAssertEqual(
            request.formEntries,
            [
                CiscoFormEntry(form: "main", option: "username", value: "max"),
                CiscoFormEntry(form: "main", option: "password", value: "secret"),
                CiscoFormEntry(form: "main", option: "group_list", value: "staff"),
                CiscoFormEntry(form: "challenge", option: "answer", value: "123456"),
            ]
        )
    }

    func testAttemptGuardAppliesFirstThenRepeatedCooldown() {
        let suiteName = "AttemptGuardTests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        let guardService = UserDefaultsAttemptGuard(defaults: suite)
        let now = Date(timeIntervalSince1970: 1_000_000)

        let first = guardService.recordAuthenticationFailure(attemptID: UUID(), now: now)
        XCTAssertEqual(first.timeIntervalSince(now), 60)
        let second = guardService.recordAuthenticationFailure(attemptID: UUID(), now: now.addingTimeInterval(10))
        XCTAssertEqual(second.timeIntervalSince(now.addingTimeInterval(10)), 30 * 60)
    }

    func testAttemptGuardDoesNotCountOneAttemptTwice() {
        let suiteName = "AttemptGuardDeduplicationTests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        let guardService = UserDefaultsAttemptGuard(defaults: suite)
        let now = Date(timeIntervalSince1970: 2_000_000)
        let attemptID = UUID()

        let first = guardService.recordAuthenticationFailure(attemptID: attemptID, now: now)
        let duplicate = guardService.recordAuthenticationFailure(attemptID: attemptID, now: now.addingTimeInterval(10))

        XCTAssertEqual(first, duplicate)
    }

    @MainActor
    func testLiveOTPIsSubmittedOnlyAfterChallenge() async throws {
        let tunnel = RecordingTunnelClient()
        let service = VPNConnectionService(passwordStore: MemoryPasswordStore(password: "secret"), attemptGuard: RecordingAttemptGuard(), tunnel: tunnel)
        try await service.connect(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max"), passwordOverride: nil, otp: "")
        tunnel.status = TunnelStatus(state: .otpRequired, message: "Enter code", attemptID: tunnel.attemptID)
        _ = try await service.refreshStatus()

        try await service.submitOTP("123456")

        XCTAssertEqual(tunnel.submittedOTPs, ["123456"])
        XCTAssertEqual(service.status.state, .authenticating)
    }

    @MainActor
    func testRefreshRecordsAuthenticationFailureOnce() async throws {
        let tunnel = RecordingTunnelClient()
        let guardService = RecordingAttemptGuard()
        let service = VPNConnectionService(passwordStore: MemoryPasswordStore(password: "secret"), attemptGuard: guardService, tunnel: tunnel)
        try await service.connect(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max"), passwordOverride: nil, otp: "")
        tunnel.authenticationFailure = true

        for _ in 0..<2 { _ = try? await service.refreshStatus() }

        XCTAssertEqual(guardService.recordedAttemptIDs.count, 1)
    }

    @MainActor
    func testAppModelKeepsPollingAfterConnectionAndReportsUnexpectedDisconnect() async throws {
        let tunnel = RecordingTunnelClient()
        let passwordStore = MemoryPasswordStore(password: "secret")
        let service = VPNConnectionService(
            passwordStore: passwordStore,
            attemptGuard: RecordingAttemptGuard(),
            tunnel: tunnel
        )
        let model = AppModel(
            profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max")),
            passwordStore: passwordStore,
            connectionService: service,
            helperInstaller: PrivilegedHelperInstaller(),
            statusPollInterval: .milliseconds(10)
        )

        await model.toggleConnection()
        tunnel.status = TunnelStatus(state: .connected, message: "VPN connected", attemptID: tunnel.attemptID)
        let didConnect = await waitUntil { model.status.state == .connected }
        XCTAssertTrue(didConnect)
        XCTAssertEqual(model.status.state, .connected)

        tunnel.status = TunnelStatus(state: .disconnected, message: "VPN-соединение прервано", attemptID: tunnel.attemptID)
        let didDisconnect = await waitUntil { model.status.state == .disconnected }
        XCTAssertTrue(didDisconnect)

        XCTAssertEqual(model.status.state, .disconnected)
        XCTAssertEqual(model.errorMessage, "VPN-соединение прервано")
    }

    @MainActor
    func testSessionExpirationIsShownWithoutAuthenticationFailure() async throws {
        let tunnel = RecordingTunnelClient()
        let passwordStore = MemoryPasswordStore(password: "secret")
        let attemptGuard = RecordingAttemptGuard()
        let notifier = RecordingSessionExpirationNotifier()
        let service = VPNConnectionService(
            passwordStore: passwordStore,
            attemptGuard: attemptGuard,
            tunnel: tunnel
        )
        let model = AppModel(
            profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "max")),
            passwordStore: passwordStore,
            connectionService: service,
            helperInstaller: PrivilegedHelperInstaller(),
            sessionExpirationNotifier: notifier,
            statusPollInterval: .milliseconds(10)
        )
        let expiration = Date().addingTimeInterval(3 * 60 * 60)

        await model.toggleConnection()
        tunnel.status = TunnelStatus(
            state: .connected,
            message: "VPN connected",
            attemptID: tunnel.attemptID,
            sessionPolicy: VPNSessionPolicy(expirationDate: expiration)
        )
        let didScheduleExpiration = await waitUntil { notifier.scheduledExpirations == [expiration] }
        XCTAssertTrue(didScheduleExpiration)

        XCTAssertEqual(notifier.scheduledExpirations, [expiration])

        tunnel.status = TunnelStatus(
            state: .sessionExpired,
            message: "Срок VPN-сеанса истёк",
            attemptID: tunnel.attemptID,
            sessionPolicy: VPNSessionPolicy(expirationDate: expiration)
        )
        let didExpire = await waitUntil { model.status.state == .sessionExpired }
        XCTAssertTrue(didExpire)

        XCTAssertEqual(model.status.state, .sessionExpired)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(attemptGuard.recordedAttemptIDs.isEmpty)
    }

    @MainActor
    func testRefreshGroupsUsesDiscoveryWithoutStartingConnection() async {
        let tunnel = RecordingTunnelClient()
        tunnel.discoveredGroups = [
            VPNGroup(id: "staff", label: "Staff"),
            VPNGroup(id: "admins", label: "Administrators"),
        ]
        let passwordStore = MemoryPasswordStore(password: "secret")
        let model = AppModel(
            profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "old", username: "max")),
            passwordStore: passwordStore,
            connectionService: VPNConnectionService(
                passwordStore: passwordStore,
                attemptGuard: RecordingAttemptGuard(),
                tunnel: tunnel
            ),
            helperInstaller: PrivilegedHelperInstaller()
        )

        await model.refreshGroups()

        XCTAssertEqual(tunnel.discoveryCount, 1)
        XCTAssertEqual(tunnel.connectionCount, 0)
        XCTAssertEqual(model.availableGroups, tunnel.discoveredGroups)
        XCTAssertEqual(model.profile.group, "staff")
    }

    @MainActor
    func testAppModelChecksSavedPasswordWithoutPrefillingForm() {
        let passwordStore = MemoryPasswordStore(password: "secret")
        let model = AppModel(
            profileStore: MemoryProfileStore(profile: VPNProfile()),
            passwordStore: passwordStore,
            connectionService: VPNConnectionService(
                passwordStore: passwordStore,
                attemptGuard: RecordingAttemptGuard(),
                tunnel: RecordingTunnelClient()
            ),
            helperInstaller: PrivilegedHelperInstaller()
        )

        XCTAssertEqual(model.password, "")
        XCTAssertTrue(model.hasStoredPassword)
    }

    @MainActor
    func testCancelPendingStartIgnoresLateSuccessAndAllowsReconnect() async {
        let tunnel = RecordingTunnelClient()
        tunnel.suspendConnect = true
        let model = makeCancellationModel(tunnel)
        let start = Task { await model.toggleConnection() }
        let started = await waitUntil { tunnel.connectContinuation != nil }
        XCTAssertTrue(started)
        XCTAssertEqual(model.connectionButtonTitle, "Отменить")
        XCTAssertFalse(model.connectionButtonDisabled)

        await model.toggleConnection()
        XCTAssertEqual(tunnel.disconnectionCount, 1)
        XCTAssertEqual(model.status.state, .disconnected)
        tunnel.connectContinuation?.resume(returning: TunnelStatus(state: .connected, message: "late", attemptID: tunnel.attemptID))
        tunnel.connectContinuation = nil
        await start.value
        XCTAssertEqual(model.status.state, .disconnected)
        XCTAssertNil(model.errorMessage)

        tunnel.suspendConnect = false
        await model.toggleConnection()
        XCTAssertEqual(tunnel.connectionCount, 2)
        XCTAssertEqual(model.status.state, .authenticating)
        await model.disconnect()
    }

    @MainActor
    func testCancellationAvailableDuringOTPAndWithEmptyGateway() async {
        let tunnel = RecordingTunnelClient()
        let model = makeCancellationModel(tunnel)
        await model.toggleConnection()
        model.profile.gateway = ""
        tunnel.status.state = .otpRequired
        let otpShown = await waitUntil { model.status.state == .otpRequired }
        XCTAssertTrue(otpShown)
        XCTAssertFalse(model.connectionButtonDisabled)
        XCTAssertEqual(model.connectionButtonTitle, "Отменить")
        model.otp = "123456"
        await model.toggleConnection()
        XCTAssertEqual(model.otp, "")
        XCTAssertEqual(model.status.state, .disconnected)
    }

    @MainActor
    func testFailedDisconnectCanBeRetried() async {
        let tunnel = RecordingTunnelClient()
        let model = makeCancellationModel(tunnel)
        await model.toggleConnection()
        tunnel.failDisconnect = true
        let stopped = await model.disconnect()
        XCTAssertFalse(stopped)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.connectionButtonDisabled)
        tunnel.failDisconnect = false
        await model.toggleConnection()
        XCTAssertEqual(tunnel.disconnectionCount, 2)
        XCTAssertEqual(model.status.state, .disconnected)
    }

    @MainActor
    func testCancelledGroupDiscoveryDoesNotChangeProfileOrStartVPN() async {
        let tunnel = RecordingTunnelClient()
        tunnel.suspendDiscovery = true
        let model = makeCancellationModel(tunnel)
        model.profile.group = ""
        let start = Task { await model.toggleConnection() }
        let started = await waitUntil { tunnel.discoveryContinuation != nil }
        XCTAssertTrue(started)
        XCTAssertFalse(model.connectionButtonDisabled)
        await model.toggleConnection()
        tunnel.discoveryContinuation?.resume(returning: [VPNGroup(id: "late", label: "Late")])
        tunnel.discoveryContinuation = nil
        await start.value
        XCTAssertEqual(model.profile.group, "")
        XCTAssertTrue(model.availableGroups.isEmpty)
        XCTAssertEqual(tunnel.connectionCount, 0)
        XCTAssertEqual(model.status.state, .disconnected)
    }

    @MainActor
    func testLateStatusReplyCannotReviveCancelledSession() async {
        let tunnel = RecordingTunnelClient()
        tunnel.suspendStatus = true
        let model = makeCancellationModel(tunnel)
        await model.toggleConnection()
        let polling = await waitUntil { tunnel.statusContinuation != nil }
        XCTAssertTrue(polling)
        await model.disconnect()
        tunnel.statusContinuation?.resume(returning: TunnelStatus(state: .connected, message: "late", attemptID: tunnel.attemptID))
        tunnel.statusContinuation = nil
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(model.status.state, .disconnected)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testHelperReplyIgnoresDuplicateCompletion() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let reply = HelperReplyCompletion(continuation: continuation)
            reply.finish(.success(()))
            reply.finish(.failure(VPNError.authenticationTimeout))
        }
    }

    @MainActor
    func testMenuBarReopenReusesPopoverWithoutMainWindow() async {
        _ = NSApplication.shared
        let controller = MenuBarPopoverController(model: makeCancellationModel(RecordingTunnelClient()))
        controller.showPopover()
        let visibleWindows = NSApplication.shared.windows.filter(\.isVisible)
        XCTAssertFalse(visibleWindows.isEmpty)
        XCTAssertFalse(visibleWindows.contains { $0.title == "OpenConnect Native" })

        controller.showPopover()
        XCTAssertEqual(
            Set(NSApplication.shared.windows.filter(\.isVisible).map(\.windowNumber)),
            Set(visibleWindows.map(\.windowNumber))
        )
        controller.closePopover()
        XCTAssertFalse(controller.isShown)
        try? await Task.sleep(for: .milliseconds(100))
        controller.showPopover()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(controller.isShown)
        controller.closePopover()
    }

    @MainActor
    func testStatusButtonActionTogglesPanelTwice() async throws {
        let controller = MenuBarPopoverController(model: makeCancellationModel(RecordingTunnelClient()))
        let button = try XCTUnwrap(controller.statusButton)
        try await Task.sleep(for: .milliseconds(150))
        button.performClick(nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(controller.isShown)
        try await Task.sleep(for: .milliseconds(150))
        button.performClick(nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(controller.isShown)
    }

    @MainActor
    func testPopoverClosesForEscapeAndOutsideClick() throws {
        let controller = MenuBarPopoverController(model: makeCancellationModel(RecordingTunnelClient()))
        controller.showPopover()
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertNil(controller.handleLocalEvent(escape))
        XCTAssertFalse(controller.isShown)
        controller.showPopover()
        let outside = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertNotNil(controller.handleLocalEvent(outside))
        XCTAssertFalse(controller.isShown)
    }

    @MainActor
    func testHostingSizeUpdatesAreDeferredUntilAfterLayout() async throws {
        var sizes: [CGSize] = []
        let host = ContentSizedHostingController(rootView: Text("Size").frame(width: 460, height: 100)) { sizes.append($0) }
        host.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(sizes.isEmpty)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(sizes.last?.width, 460)
        XCTAssertEqual(sizes.last?.height, 100)
    }

    @MainActor
    func testHiddenPopoverCachesContentAndPausesActivity() {
        let model = makeCancellationModel(RecordingTunnelClient())
        let controller = MenuBarPopoverController(model: model)
        XCTAssertFalse(controller.hasLoadedContent)
        controller.showPopover()
        XCTAssertTrue(controller.hasLoadedContent)
        model.otp = "test-otp"
        let profile = model.profile
        let identity = controller.contentControllerIdentity
        XCTAssertTrue(controller.isContentActive)
        controller.closePopover()
        XCTAssertTrue(controller.hasLoadedContent)
        XCTAssertFalse(controller.isContentActive)
        controller.showPopover()
        XCTAssertTrue(controller.isContentActive)
        XCTAssertEqual(controller.contentControllerIdentity, identity)
        XCTAssertEqual(model.profile, profile)
        XCTAssertEqual(model.otp, "test-otp")
        controller.closePopover()
    }

    @MainActor
    func testJournalRecordsRapidChangesWithoutPollingOrCommands() async {
        let model = makeCancellationModel(RecordingTunnelClient())
        let journal = VPNSessionJournal()
        let controller = AutomationController(model: model, journal: journal)
        model.status = TunnelStatus(state: .connecting, message: "Test", attemptID: UUID())
        model.status.state = .authenticating
        model.status.state = .otpRequired
        model.status.state = .connected
        model.status.state = .disconnected
        XCTAssertEqual(journal.events.map(\.state), ["disconnected", "connecting", "authenticating", "otpRequired", "connected", "disconnected"])
        let count = journal.events.count
        controller.recordState()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(journal.events.count, count)
    }

    @MainActor
    func testHelperPollingStopsAfterDisconnectionAndDoesNotRunWhileIdle() async throws {
        let tunnel = RecordingTunnelClient()
        let model = makeCancellationModel(tunnel)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(tunnel.statusReadCount, 0)
        await model.toggleConnection()
        tunnel.status = .disconnected
        let stopped = await waitUntil { model.status.state == .disconnected }
        XCTAssertTrue(stopped)
        let reads = tunnel.statusReadCount
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(tunnel.statusReadCount, reads)
    }

    @MainActor
    func testButtonFeedbackIsSynchronousAndRepeatedStopIsIgnored() async throws {
        let tunnel = RecordingTunnelClient()
        tunnel.suspendConnect = true
        let model = makeCancellationModel(tunnel)
        model.connectionButtonPressed()
        XCTAssertEqual(model.status.state, .connecting)
        XCTAssertEqual(model.connectionButtonTitle, "Отменить")
        for _ in 0..<100 {
            if tunnel.connectContinuation != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(tunnel.connectContinuation)
        model.connectionButtonPressed()
        XCTAssertEqual(model.status.state, .disconnecting)
        XCTAssertTrue(model.connectionButtonDisabled)
        model.connectionButtonPressed()
        let stopped = await waitUntil { model.status.state == .disconnected }
        XCTAssertTrue(stopped)
        XCTAssertEqual(tunnel.disconnectionCount, 1)
        tunnel.connectContinuation?.resume(returning: .disconnected)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(model.status.state, .disconnected)
    }

    @MainActor
    func testErrorsUseShortRedStatusEvenWhenDisconnectionIsUnconfirmed() {
        let model = makeCancellationModel(RecordingTunnelClient())
        let message = "Авторизация не завершена: ошибка обмена со шлюзом (код OpenConnect: -5)\nПоследний этап: Связь со шлюзом."
        model.errorMessage = message
        model.status.state = .failed
        let view = RootView(model: model)
        XCTAssertEqual(view.statusText(at: Date()), "Ошибка связи со шлюзом")
        XCTAssertEqual(view.statusColor(at: Date()), .red)
        model.status.state = .connecting
        model.errorMessage = "Не удалось подтвердить отключение VPN"
        XCTAssertEqual(view.statusText(at: Date()), "Отключение не подтверждено")
        XCTAssertEqual(view.statusColor(at: Date()), .red)
        XCTAssertFalse(model.connectionButtonDisabled)
        model.errorMessage = nil
        model.status.state = .disconnected
        XCTAssertEqual(view.statusText(at: Date()), "Отключено")
        XCTAssertNotEqual(view.statusColor(at: Date()), .red)
    }

    func testUnknownErrorsStayShortAndDoNotInferRejectedCredentials() {
        XCTAssertEqual(VPNErrorSummary.text(for: String(repeating: "Unknown server error ", count: 100)), "Ошибка подключения")
        XCTAssertEqual(VPNErrorSummary.text(for: "OpenConnect: -5"), "Ошибка подключения")
    }

    @MainActor
    func testCompactPanelHidesProfileFieldsAndFirstLaunchShowsSettings() async throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["OPENCONNECT_LAYOUT_SNAPSHOTS"] != nil {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            NSApplication.shared.applicationIconImage = NSImage(contentsOf: root.appendingPathComponent("App/Resources/OpenConnectNative.icns"))
        }
        let model = makeCancellationModel(RecordingTunnelClient())
        model.profile = VPNProfile(gateway: "https://vpn.example.test", group: "staff", username: "test-user")
        model.password = "fixture"
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        for state in [TunnelState.disconnected, .connected, .otpRequired, .failed] {
            model.status.state = state
            model.status.sessionPolicy = state == .connected ? VPNSessionPolicy(expirationDate: Date().addingTimeInterval(86400)) : .empty
            model.errorMessage = state == .failed ? "Ошибка обмена со шлюзом" : nil
            let host = NSHostingView(rootView: RootView(model: model).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(x: 0, y: 0, width: 460, height: 1)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 320, accuracy: 1)
            XCTAssertLessThan(host.fittingSize.height, 210)
            XCTAssertFalse(fields(host).contains { $0.placeholderString == "vpn.example.com" })
            XCTAssertEqual(fields(host).contains { $0.placeholderString == "Код OTP" }, state == .otpRequired)
            if let directory = ProcessInfo.processInfo.environment["OPENCONNECT_LAYOUT_SNAPSHOTS"],
               let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("compact-\(state.rawValue).png"))
            }
        }
        model.profile = VPNProfile()
        model.password = ""
        model.errorMessage = nil
        for state in [TunnelState.connecting, .authenticating, .otpRequired, .connected, .disconnecting] {
            model.status.state = state
            XCTAssertFalse(RootView(model: model).needsConfiguration)
        }
        model.status.state = .disconnected
        XCTAssertTrue(RootView(model: model).needsConfiguration)
        XCTAssertFalse(model.saveProfileSettings())
        let host = NSHostingView(rootView: RootView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 460, height: 1)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(host.fittingSize.width, 360, accuracy: 1)
        XCTAssertTrue(fields(host).contains { $0.placeholderString == "vpn.example.com" })
        model.profile = VPNProfile(gateway: "https://vpn.example.test", group: "staff", username: "test-user")
        model.password = "fixture"
        XCTAssertTrue(model.saveProfileSettings())
        XCTAssertFalse(RootView(model: model).needsConfiguration)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testFirstPasswordEntryStaysOpenAndOTPReplacesSettings() async throws {
        let model = makeCancellationModel(RecordingTunnelClient())
        model.profile.username = "new-test-user"
        XCTAssertFalse(model.hasStoredPassword)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 250),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: RootView(model: model))
        window.contentView = host
        func field(_ view: NSView, named name: String) -> NSTextField? {
            if let text = view as? NSTextField, text.placeholderString == name { return text }
            return view.subviews.lazy.compactMap { field($0, named: name) }.first
        }
        func render() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        try await render()
        let password = try XCTUnwrap(field(host, named: "Пароль"))
        XCTAssertTrue(password.isEditable)
        password.stringValue = "x"
        password.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: password))
        try await render()
        XCTAssertEqual(model.password, "x")
        XCTAssertTrue(field(host, named: "Пароль") === password)
        model.status.state = .otpRequired
        model.password = ""
        try await render()
        XCTAssertNotNil(field(host, named: "Код OTP"))
        XCTAssertNil(field(host, named: "Пароль"))
        withExtendedLifetime(window) {}
    }

    @MainActor
    func testCachedPanelOpenTimings() {
        _ = NSApplication.shared
        let controller = MenuBarPopoverController(model: makeCancellationModel(RecordingTunnelClient()))
        controller.showPopover()
        controller.closePopover()
        for _ in 0..<10 {
            controller.showPopover()
            controller.closePopover()
        }
        let warm = PerformanceMeasurements.shared.snapshot().filter { $0["operation"] as? String == "panelWarmOpen" }
            .suffix(10).compactMap { $0["milliseconds"] as? Double }.sorted()
        XCTAssertEqual(warm.count, 10)
        print("Panel open handler median (10 cached opens): \(warm[warm.count / 2]) ms")
    }

    func testPerformanceMeasurementsAreBoundedAndHaveNoPayloads() {
        let measurements = PerformanceMeasurements()
        for _ in 0..<100 { measurements.record(.buttonFeedback, since: PerformanceMeasurements.start()) }
        let result = measurements.snapshot()
        XCTAssertEqual(result.count, 64)
        XCTAssertEqual(Set(result[0].keys), ["operation", "milliseconds"])
    }

    func testStageTimingsSeparateOTPWait() throws {
        let progress = try XCTUnwrap(VPNConnectionProgress(propertyList: [
            "stage": "tlsTunnel", "stageStartedAt": 1050.0,
            "events": [["stage": "contacting", "time": 1000.0],
                       ["stage": "waitingOTP", "time": 1002.0],
                       ["stage": "checkingOTP", "time": 1048.0],
                       ["stage": "tlsTunnel", "time": 1050.0]]
        ]))
        XCTAssertEqual(progress.completedStageTimings.compactMap { $0["stage"] as? String }, ["contacting", "waitingOTP", "checkingOTP"])
        XCTAssertEqual(progress.completedStageTimings.compactMap { $0["milliseconds"] as? Double }, [2000, 46000, 2000])
    }

    @MainActor
    func testSlowPasswordReadDoesNotBlockMainActor() async throws {
        let store = SlowPasswordStore()
        let read = Task { try await PasswordStoreWorker.read(store) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(store.finished)
        let password = try await read.value
        XCTAssertEqual(password, "test-secret")
        XCTAssertFalse(store.ranOnMainThread)
    }

    @MainActor
    func testPopoverCanCloseWhileConnectionWaits() async throws {
        let tunnel = RecordingTunnelClient()
        tunnel.suspendConnect = true
        let model = makeCancellationModel(tunnel)
        let controller = MenuBarPopoverController(model: model)
        let connect = Task { await model.toggleConnection() }
        for _ in 0..<100 {
            if tunnel.connectContinuation != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(tunnel.connectContinuation)
        controller.showPopover()
        controller.closePopover()
        XCTAssertFalse(controller.isShown)
        XCTAssertTrue(model.status.canDisconnect)
        let disconnected = await model.disconnect()
        XCTAssertTrue(disconnected)
        tunnel.connectContinuation?.resume(returning: .disconnected)
        await connect.value
        XCTAssertEqual(model.status.state, .disconnected)
    }

    @MainActor
    func testConnectionLayoutFitsOTPAndLongProfileValues() async throws {
        _ = NSApplication.shared
        let model = makeCancellationModel(RecordingTunnelClient())
        model.profile.gateway = "https://" + String(repeating: "long-gateway-", count: 20) + "example.test"
        model.profile.username = String(repeating: "long-user-", count: 30)
        model.profile.group = String(repeating: "long-group-", count: 30)
        model.password = String(repeating: "test-password-", count: 30)
        model.otp = "123456"
        model.availableGroups = [VPNGroup(id: model.profile.group, label: String(repeating: "Very long VPN group ", count: 30))]
        var sizes: [TunnelState: CGSize] = [:]
        for state in [TunnelState.disconnected, .connecting, .otpRequired, .connected, .disconnecting, .failed] {
            model.status = TunnelStatus(state: state, message: "Test", attemptID: nil)
            let host = NSHostingView(rootView: RootView(model: model).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light))
            host.frame = NSRect(x: 0, y: 0, width: 460, height: 1)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            let size = host.fittingSize
            sizes[state] = size
            XCTAssertEqual(size.width, 320, accuracy: 1, "Width changed for \(state)")
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            func textFields(in view: NSView) -> [NSTextField] {
                (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
            }
            for field in textFields(in: host) where field.isBezeled {
                XCTAssertGreaterThanOrEqual(field.frame.width, 200, "Input collapsed for \(state)")
                let frame = field.convert(field.bounds, to: host)
                XCTAssertGreaterThanOrEqual(frame.minX, 0)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 1)
                XCTAssertGreaterThanOrEqual(frame.minY, 0)
                XCTAssertLessThanOrEqual(frame.maxY, size.height + 1)
            }
            XCTAssertGreaterThan(size.height, 90)
            XCTAssertLessThan(size.height, 400)
            if let directory = ProcessInfo.processInfo.environment["OPENCONNECT_LAYOUT_SNAPSHOTS"],
               let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("layout-\(state.rawValue).png"))
            }
        }
        let normal = try XCTUnwrap(sizes[.connecting])
        let otp = try XCTUnwrap(sizes[.otpRequired])
        XCTAssertGreaterThan(otp.height, normal.height + 20, "OTP must grow the container instead of overflowing it")
    }

    @MainActor
    func testProfileFieldsKeepIdentityAndGeometryWhenConnectionLocksThem() async throws {
        for scheme in [ColorScheme.light, .dark] {
            for hasGroups in [false, true] {
                let model = makeCancellationModel(RecordingTunnelClient())
                if hasGroups { model.availableGroups = [VPNGroup(id: "staff", label: "Staff")] }
                let host = NSHostingView(rootView: ProfileSettingsView(model: model, done: {})
                    .padding(14).frame(width: 360).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme))
                host.frame = NSRect(x: 0, y: 0, width: 460, height: 300)
                func fields(_ view: NSView) -> [NSTextField] {
                    (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
                }
                var originals: [String: NSTextField] = [:]
                var geometry: [String: CGRect] = [:]
                for state in [TunnelState.disconnected, .connecting, .authenticating, .otpRequired, .connected, .disconnecting, .failed, .disconnected] {
                    model.status = TunnelStatus(state: state, message: "Test", attemptID: nil)
                    try await Task.sleep(for: .milliseconds(40))
                    host.setFrameSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    let profile = fields(host).filter { ["vpn.example.com", "Логин", "Пароль", "Сохранён в Связке ключей", "Группа"].contains($0.placeholderString ?? "") }
                    XCTAssertEqual(profile.count, hasGroups ? 3 : 4)
                    for field in profile {
                        let key = try XCTUnwrap(field.placeholderString)
                        let rect = field.convert(field.bounds, to: host)
                        let fromTop = CGRect(x: rect.minX, y: host.isFlipped ? rect.minY : host.bounds.height - rect.maxY, width: rect.width, height: rect.height)
                        if let original = originals[key], let expected = geometry[key] {
                            XCTAssertTrue(field === original, "Control replaced for \(key), \(state)")
                            XCTAssertEqual(fromTop.minX, expected.minX, accuracy: 0.5)
                            XCTAssertEqual(fromTop.minY, expected.minY, accuracy: 0.5)
                            XCTAssertEqual(fromTop.width, expected.width, accuracy: 0.5)
                            XCTAssertEqual(fromTop.height, expected.height, accuracy: 0.5)
                        } else { originals[key] = field; geometry[key] = fromTop }
                        XCTAssertEqual(field.isEditable, !state.locksProfileFields)
                        XCTAssertTrue(field.isSelectable)
                        XCTAssertTrue(field.isEnabled)
                        XCTAssertEqual(field.bezelStyle, .roundedBezel)
                    }
                    if !hasGroups, let directory = ProcessInfo.processInfo.environment["OPENCONNECT_LAYOUT_SNAPSHOTS"],
                       let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("profile-\(scheme)-\(state.rawValue).png"))
                    }
                }
            }
        }
    }

    @MainActor
    func testMenuContentReportsHeightWhenOTPIsAddedAndRemoved() async throws {
        let model = makeCancellationModel(RecordingTunnelClient())
        let popover = NSPopover()
        let controller = ContentSizedHostingController(rootView: RootView(
            model: model
        ), onSizeChange: { popover.contentSize = $0 })
        let window = NSWindow(contentRect: NSRect(x: -10000, y: 0, width: 460, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        defer { window.close() }
        let host = controller.view
        host.frame = NSRect(x: 0, y: 0, width: 460, height: 1)
        func settle() async throws {
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        try await settle()
        let initial = popover.contentSize
        model.status.state = .otpRequired
        try await settle()
        XCTAssertEqual(popover.contentSize.width, 320, accuracy: 1)
        XCTAssertGreaterThan(popover.contentSize.height, initial.height + 20)
        for state in [TunnelState.failed, .disconnected, .connecting, .otpRequired, .sessionExpired, .disconnected] {
            model.status.state = state
            model.isDiscoveringGroups = state == .disconnected
            try await settle()
            XCTAssertEqual(popover.contentSize.width, 320, accuracy: 1)
            if state == .otpRequired {
                XCTAssertGreaterThan(popover.contentSize.height, initial.height + 20)
            } else {
                XCTAssertLessThan(popover.contentSize.height, initial.height + 15)
            }
        }
    }

    @MainActor
    func testLongErrorAndDiagnosticPagesStayWithinTheirViewport() async throws {
        let longText = String(repeating: "Very long diagnostic value without sensitive data. ", count: 500)
        let pages: [(String, AnyView, CGSize)] = [
            ("error", AnyView(ConnectionDetailsView(networkInfo: .empty, connectionDetails: .empty, trafficStats: .empty, sessionPolicy: .empty, isConnected: false, close: {}, errorMessage: longText).frame(width: 432, height: 240)), CGSize(width: 432, height: 240)),
            ("network", AnyView(NetworkPolicyDetailsView(networkInfo: VPNNetworkInfo(
                isAvailable: true,
                includedRoutes: (0..<200).map { "10.\($0).0.0/16" },
                domains: [longText], proxyPAC: "https://example.test/" + longText
            )).frame(width: 432, height: 202)), CGSize(width: 432, height: 202)),
            ("certificate", AnyView(CertificateDetailsView(details: VPNConnectionDetails(propertyList: [
                "available": true, "gatewayHost": longText, "certificateFingerprint": longText
            ])).frame(width: 432, height: 202)), CGSize(width: 432, height: 202)),
            ("summary", AnyView(ConnectionDetailsView(networkInfo: .empty,
                connectionDetails: VPNConnectionDetails(propertyList: ["available": true, "serverMessage": longText]),
                trafficStats: .empty, sessionPolicy: .empty, isConnected: true, close: {},
                progress: VPNConnectionProgress(propertyList: [
                    "stage": "checkingOTP", "stageStartedAt": Date().timeIntervalSince1970,
                    "events": (0..<20).map { ["stage": "checkingOTP", "time": Date().timeIntervalSince1970 + Double($0)] as [String: Any] }
                ]), progressIsActive: true
            ).frame(width: 432, height: 202)), CGSize(width: 432, height: 202))
        ]
        for (name, page, expected) in pages {
            let host = NSHostingView(rootView: page.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light))
            host.setFrameSize(expected)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(host.fittingSize.width, expected.width, accuracy: 1, name)
            XCTAssertEqual(host.fittingSize.height, expected.height, accuracy: 1, name)
            if let directory = ProcessInfo.processInfo.environment["OPENCONNECT_LAYOUT_SNAPSHOTS"],
               let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("layout-\(name).png"))
            }
        }
    }

    @MainActor
    func testOTPReceivesKeyboardFocusOnEveryNewChallenge() async throws {
        let model = makeCancellationModel(RecordingTunnelClient())
        model.status.state = .connecting
        model.otp = "246810"
        let controller = NSHostingController(rootView: RootView(
            model: model
        ))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for _ in 0..<2 {
            controller.view.layoutSubtreeIfNeeded()
            model.status.state = .otpRequired
            let focused = await waitUntil {
                controller.view.layoutSubtreeIfNeeded()
                guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
                return editor.string == model.otp
            }
            XCTAssertTrue(focused, "New OTP field should own the keyboard field editor")
            model.status.state = .authenticating
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testHelperDeathAndStalledOTPProduceStageSpecificErrors() throws {
        let start = Date(timeIntervalSince1970: 1000)
        let progress = try XCTUnwrap(VPNConnectionProgress(propertyList: [
            "stage": "checkingOTP", "stageStartedAt": 1000.0,
            "events": [["stage": "checkingOTP", "time": 1000.0]]
        ]))
        XCTAssertThrowsError(try HelperSessionHealth.check(processAlive: false, progress: progress, startedAt: start, now: start)) {
            XCTAssertTrue($0.localizedDescription.contains("неожиданно завершился"))
            XCTAssertTrue($0.localizedDescription.contains("Проверка OTP"))
            XCTAssertFalse($0 is AuthenticationFailure)
        }
        XCTAssertNoThrow(try HelperSessionHealth.check(processAlive: true, progress: progress, startedAt: start, now: start.addingTimeInterval(44)))
        XCTAssertThrowsError(try HelperSessionHealth.check(processAlive: true, progress: progress, startedAt: start, now: start.addingTimeInterval(51)))
        XCTAssertThrowsError(try HelperSessionHealth.check(processAlive: nil, progress: nil, startedAt: start, now: start.addingTimeInterval(11)))
        let connected = VPNConnectionProgress(propertyList: ["stage": "connected", "stageStartedAt": 1000.0])
        XCTAssertNoThrow(try HelperSessionHealth.check(processAlive: true, progress: connected, startedAt: start, now: start.addingTimeInterval(86400)))
    }

    @MainActor
    func testHelperCrashAfterOTPStopsSpinnerWithoutAuthenticationCooldown() async throws {
        let tunnel = RecordingTunnelClient()
        let guardService = RecordingAttemptGuard()
        let passwords = MemoryPasswordStore(password: "secret")
        let service = VPNConnectionService(passwordStore: passwords, attemptGuard: guardService, tunnel: tunnel)
        let model = AppModel(profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "test")), passwordStore: passwords, connectionService: service, helperInstaller: PrivilegedHelperInstaller(), statusPollInterval: .milliseconds(10))
        await model.toggleConnection()
        let progress = VPNConnectionProgress(propertyList: ["stage": "checkingOTP", "stageStartedAt": Date().timeIntervalSince1970])
        tunnel.statusError = TunnelDiagnosticFailure(message: "Системный VPN-компонент неожиданно завершился", progress: progress)
        let failed = await waitUntil { model.status.state == .failed }
        XCTAssertTrue(failed)
        XCTAssertEqual(model.status.progress?.stage, .checkingOTP)
        XCTAssertTrue(model.errorMessage?.contains("Проверка OTP") == true)
        XCTAssertTrue(guardService.recordedAttemptIDs.isEmpty)
        XCTAssertFalse(model.status.isBusy)
    }

    func testProgressRejectsUnknownStagesAndDropsUnapprovedMetadata() throws {
        XCTAssertNil(VPNConnectionProgress(propertyList: ["stage": "raw server text", "stageStartedAt": 1.0]))
        let progress = try XCTUnwrap(VPNConnectionProgress(propertyList: [
            "stage": "checkingOTP", "stageStartedAt": 1.0, "password": "fixture-secret",
            "events": [["stage": "checkingOTP", "time": 1.0, "otp": "fixture-otp"], ["stage": "unknown", "time": 1.0]]
        ]))
        XCTAssertEqual(progress.events.count, 1)
        XCTAssertFalse(String(describing: progress).contains("fixture-secret"))
        XCTAssertFalse(String(describing: progress).contains("fixture-otp"))
    }

    @MainActor
    func testAutomationConnectIsIdempotentAndDisconnectIsExplicit() async throws {
        let tunnel = RecordingTunnelClient()
        let model = makeCancellationModel(tunnel)
        let controller = AutomationController(model: model)
        let connect = Data(#"{"command":"connect"}"#.utf8)
        _ = controller.handle(connect)
        _ = controller.handle(connect)
        let started = await waitUntil { tunnel.connectionCount == 1 }
        XCTAssertTrue(started)
        _ = controller.handle(connect)
        XCTAssertEqual(tunnel.connectionCount, 1)
        XCTAssertEqual(tunnel.disconnectionCount, 0)
        _ = controller.handle(Data(#"{"command":"disconnect"}"#.utf8))
        let stopped = await waitUntil { model.status.state == .disconnected }
        XCTAssertTrue(stopped)
        XCTAssertEqual(tunnel.disconnectionCount, 1)
    }

    @MainActor
    func testAutomationImmediateDisconnectCancelsQueuedConnect() async {
        let tunnel = RecordingTunnelClient()
        let model = makeCancellationModel(tunnel)
        let controller = AutomationController(model: model)
        _ = controller.handle(Data(#"{"command":"connect"}"#.utf8))
        _ = controller.handle(Data(#"{"command":"disconnect"}"#.utf8))
        let stopped = await waitUntil { tunnel.disconnectionCount == 1 }
        XCTAssertTrue(stopped)
        XCTAssertEqual(tunnel.connectionCount, 0)
        XCTAssertEqual(model.status.state, .disconnected)
    }

    @MainActor
    func testAutomationRedactsSecretsAndRejectsStaleOTP() throws {
        let model = makeCancellationModel(RecordingTunnelClient())
        model.password = "fixture-private-password"
        model.otp = "fixture-private-otp"
        model.errorMessage = "server echoed fixture-private-password"
        model.status = TunnelStatus(state: .otpRequired, message: "fixture-private-otp", attemptID: UUID())
        let controller = AutomationController(model: model)
        for command in ["status", "logs"] {
            let result = controller.handle(Data("{\"command\":\"\(command)\"}".utf8))
            XCTAssertFalse(String(decoding: result, as: UTF8.self).contains("fixture-private"))
        }
        let rejected = controller.handle(Data(#"{"command":"otp","attemptID":"stale","otp":"123456"}"#.utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: rejected) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(model.otp, "fixture-private-otp")
        let malformed = controller.handle(Data("invalid".utf8))
        XCTAssertTrue(String(decoding: malformed, as: UTF8.self).contains("invalid_request"))
    }

    @MainActor
    func testAutomationOTPSubmissionRejectsDuplicateAndHidesOldChallenge() throws {
        let model = makeCancellationModel(RecordingTunnelClient())
        let attempt = UUID()
        model.status = TunnelStatus(state: .otpRequired, message: "OTP", attemptID: attempt)
        let controller = AutomationController(model: model)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: controller.handle(Data(#"{"command":"status"}"#.utf8))) as? [String: Any])
        let challenge = try XCTUnwrap(status["challengeID"] as? String)
        let request = try JSONSerialization.data(withJSONObject: ["command": "otp", "attemptID": attempt.uuidString,
                                                                 "challengeID": challenge, "otp": "fixture-code"])
        func decode(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }
        XCTAssertEqual(try decode(controller.handle(request))["ok"] as? Bool, true)
        XCTAssertEqual(try decode(controller.handle(request))["ok"] as? Bool, false)
        XCTAssertEqual(try decode(controller.handle(Data(#"{"command":"status"}"#.utf8)))["state"] as? String, "authenticating")
        XCTAssertFalse(String(decoding: controller.handle(Data(#"{"command":"sessions"}"#.utf8)), as: UTF8.self).contains("fixture-code"))
    }

    @MainActor
    func testAutomationRejectsExpiredChallengeAndDoesNotExposeStaleInfo() throws {
        let model = makeCancellationModel(RecordingTunnelClient())
        let attempt = UUID()
        model.status = TunnelStatus(state: .otpRequired, message: "OTP", attemptID: attempt)
        model.status.progress = VPNConnectionProgress(propertyList: ["stage": "waitingOTP", "stageStartedAt": Date().addingTimeInterval(-61).timeIntervalSince1970])
        let controller = AutomationController(model: model)
        let data = try JSONSerialization.data(withJSONObject: ["command": "otp", "attemptID": attempt.uuidString, "otp": "fixture-code"])
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: controller.handle(data)) as? [String: Any])
        XCTAssertEqual(result["ok"] as? Bool, false)
        model.status.state = .connected
        model.status.sessionPolicy = VPNSessionPolicy(expirationDate: Date().addingTimeInterval(500), idleTimeout: 60)
        var info = try XCTUnwrap(JSONSerialization.jsonObject(with: controller.handle(Data(#"{"command":"info"}"#.utf8))) as? [String: Any])
        XCTAssertEqual(info["idleTimeoutSeconds"] as? Int, 60)
        XCTAssertGreaterThan(info["remainingSeconds"] as? Int ?? 0, 490)
        model.status.state = .disconnected
        info = try XCTUnwrap(JSONSerialization.jsonObject(with: controller.handle(Data(#"{"command":"info"}"#.utf8))) as? [String: Any])
        XCTAssertEqual(info["active"] as? Bool, false)
        XCTAssertNil(info["receivedBytes"])
    }

    @MainActor
    func testFailedGatewayEventSurvivesRestartWithoutProtocolText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = makeCancellationModel(RecordingTunnelClient())
        let journal = VPNSessionJournal(directory: directory)
        let controller = AutomationController(model: model, journal: journal)
        let progress = VPNConnectionProgress(propertyList: ["stage": "contacting", "stageStartedAt": 123.0,
                                                            "gatewayCode": NSNumber(value: -5), "gatewaySignal": "dns"])
        let attempt = UUID()
        model.status = TunnelStatus(state: .failed, message: "private.example", attemptID: attempt, progress: progress)
        let response = await controller.handle(Data(#"{"command":"logs"}"#.utf8))
        let logs = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        XCTAssertEqual((logs["events"] as? [[String: Any]])?.last?["gatewayCode"] as? Int, -5)
        await journal.flush()
        let saved = VPNSessionJournal(directory: directory)
        XCTAssertEqual(saved.snapshot().last?["gatewaySignal"] as? String, "dns")
        XCTAssertEqual(saved.events.last?.attempt, attempt)
        let bytes = try Data(contentsOf: directory.appendingPathComponent("sessions.json"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private.example"))
    }

    func testSessionJournalPersistsBoundsAndExpiresWithoutSecrets() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let journal = VPNSessionJournal(directory: directory, limit: 2)
        let session = UUID()
        let attempt = UUID()
        journal.append(state: .connecting, stage: .contacting, attempt: attempt, appSession: session, hasError: false, now: now.addingTimeInterval(-40 * 86400))
        journal.append(state: .connected, stage: .connected, attempt: attempt, appSession: session, hasError: false, now: now.addingTimeInterval(-2))
        journal.append(state: .disconnecting, stage: nil, attempt: attempt, appSession: session, hasError: false, now: now.addingTimeInterval(-1))
        journal.append(state: .disconnected, stage: nil, attempt: attempt, appSession: session, hasError: false, now: now)
        await journal.flush()
        let reloaded = VPNSessionJournal(directory: directory, limit: 2)
        XCTAssertTrue(reloaded.storageAvailable)
        XCTAssertEqual(reloaded.events.count, 2)
        XCTAssertEqual(reloaded.events.last?.state, "disconnected")
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("sessions.json").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(reloaded.snapshot(now: now.addingTimeInterval(31 * 86400)).isEmpty)
        await reloaded.flush()
    }

    @MainActor
    private func makeCancellationModel(_ tunnel: RecordingTunnelClient) -> AppModel {
        let passwords = MemoryPasswordStore(password: "secret")
        return AppModel(
            profileStore: MemoryProfileStore(profile: VPNProfile(gateway: "vpn.example.test", group: "staff", username: "test")),
            passwordStore: passwords,
            connectionService: VPNConnectionService(passwordStore: passwords, attemptGuard: RecordingAttemptGuard(), tunnel: tunnel),
            helperInstaller: PrivilegedHelperInstaller(),
            statusPollInterval: .milliseconds(10)
        )
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

}

private final class MemoryProfileStore: VPNProfileStore {
    var profile: VPNProfile
    init(profile: VPNProfile) { self.profile = profile }
    func load() -> VPNProfile { profile }
    func save(_ profile: VPNProfile) throws { self.profile = profile }
}

private final class MemoryPasswordStore: PasswordStore {
    var password: String?
    init(password: String?) { self.password = password }
    var hasPassword: Bool { password?.isEmpty == false }
    func read() throws -> String? { password }
    func save(_ password: String) throws { self.password = password }
    func delete() throws { password = nil }
}

private final class RecordingAttemptGuard: AttemptGuard {
    var recordedAttemptIDs: [UUID] = []
    func retryDate(now: Date) -> Date? { nil }
    func recordAuthenticationFailure(attemptID: UUID, now: Date) -> Date {
        if !recordedAttemptIDs.contains(attemptID) { recordedAttemptIDs.append(attemptID) }
        return now.addingTimeInterval(60)
    }
    func resetAfterSuccess() {}
}

@MainActor
private final class RecordingSessionExpirationNotifier: SessionExpirationNotifying {
    var scheduledExpirations: [Date] = []
    var cancellationCount = 0

    func schedule(expiration: Date) async {
        scheduledExpirations.append(expiration)
    }

    func cancel() {
        cancellationCount += 1
    }
}

@MainActor
private final class RecordingTunnelClient: TunnelClient {
    var status = TunnelStatus(state: .authenticating, message: "Authenticating", attemptID: nil)
    var initialConnectionStatus: TunnelStatus?
    var discoveredGroups = [VPNGroup(id: "staff", label: "Staff")]
    var discoveryCount = 0
    var connectionCount = 0
    var statusReadCount = 0
    var submittedOTPs: [String] = []
    var authenticationFailure = false
    var statusError: Error?
    var attemptID: UUID?
    var disconnectionCount = 0
    var failDisconnect = false
    var suspendConnect = false
    var suspendDiscovery = false
    var suspendStatus = false
    var connectContinuation: CheckedContinuation<TunnelStatus, Error>?
    var discoveryContinuation: CheckedContinuation<[VPNGroup], Error>?
    var statusContinuation: CheckedContinuation<TunnelStatus, Error>?
    func discoverGroups(gateway: URL) async throws -> [VPNGroup] {
        discoveryCount += 1
        if suspendDiscovery { return try await withCheckedThrowingContinuation { discoveryContinuation = $0 } }
        return discoveredGroups
    }
    func connect(request: CiscoAuthenticationRequest) async throws -> TunnelStatus {
        connectionCount += 1
        if let initialConnectionStatus { status = initialConnectionStatus }
        attemptID = request.attemptID
        status.attemptID = request.attemptID
        if suspendConnect { return try await withCheckedThrowingContinuation { connectContinuation = $0 } }
        return status
    }
    func submitOTP(_ value: String) async throws { submittedOTPs.append(value) }
    func disconnect() async throws -> TunnelStatus {
        disconnectionCount += 1
        if failDisconnect { throw VPNError.helperFailure("No reply") }
        return .disconnected
    }
    func currentStatus() async throws -> TunnelStatus {
        statusReadCount += 1
        if suspendStatus { return try await withCheckedThrowingContinuation { statusContinuation = $0 } }
        if let statusError { throw statusError }
        if authenticationFailure { throw AuthenticationFailure(message: "Rejected") }
        return status
    }
}

private final class SlowPasswordStore: PasswordStore, @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var mainThread = true
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return completed }
    var ranOnMainThread: Bool { lock.lock(); defer { lock.unlock() }; return mainThread }
    var hasPassword: Bool { true }
    func read() throws -> String? {
        Thread.sleep(forTimeInterval: 0.2)
        lock.lock(); completed = true; mainThread = Thread.isMainThread; lock.unlock()
        return "test-secret"
    }
    func save(_ password: String) throws {}
    func delete() throws {}
}
