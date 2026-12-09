import Foundation
import UserNotifications
import XCTest
@testable import SitRight

@MainActor
final class NotificationManagerTests: XCTestCase {
    func testApplicationActivationRefreshesDeniedAuthorizationToAuthorized() async {
        let client = NotificationCenterClientStub(status: .denied)
        let activationCenter = NotificationCenter()
        let activationName = Notification.Name("NotificationManagerTests.didBecomeActive")
        let manager = NotificationManager(
            client: client,
            activationNotificationCenter: activationCenter,
            didBecomeActiveNotification: activationName
        )

        let observedDenied = await waitUntil { manager.authorizationStatus == .denied }
        XCTAssertTrue(observedDenied)
        XCTAssertEqual(manager.lastErrorMessage, "系统通知权限已关闭")
        XCTAssertTrue(client.didSetDelegate)

        client.status = .authorized
        activationCenter.post(name: activationName, object: nil)

        let observedAuthorized = await waitUntil { manager.authorizationStatus == .authorized }
        XCTAssertTrue(observedAuthorized)
        XCTAssertNil(manager.lastErrorMessage)
    }

    func testChangingLanguageReRegistersNotificationActionsWithoutStartingStatusRefresh() async {
        let client = NotificationCenterClientStub(status: .authorized)
        let manager = NotificationManager(client: client)
        let observedInitialStatus = await waitUntil {
            manager.authorizationStatus == .authorized
        }
        XCTAssertTrue(observedInitialStatus)
        let authorizationQueryCount = client.authorizationStatusCallCount

        manager.setLanguage(.english)
        await Task.yield()

        let actions = client.categories.first {
            $0.identifier == NotificationManager.englishReminderCategoryIdentifier
        }?.actions ?? []
        XCTAssertEqual(actions.map(\.title), [
            "Start a 1-minute break",
            "Remind me in 5 minutes"
        ])
        XCTAssertEqual(client.categories.count, 4)
        XCTAssertEqual(client.authorizationStatusCallCount, authorizationQueryCount)
    }

    func testLanguageChangeDoesNotInvalidatePendingAuthorizationResult() async {
        let client = NotificationCenterClientStub(status: .notDetermined)
        let manager = NotificationManager(client: client)
        let observedInitialStatus = await waitUntil {
            client.authorizationStatusCallCount > 0
        }
        XCTAssertTrue(observedInitialStatus)

        manager.requestAuthorizationIfNeeded()
        let observedRequest = await waitUntil { client.hasPendingAuthorizationRequest }
        XCTAssertTrue(observedRequest)

        manager.setLanguage(.english)
        client.completeAuthorizationRequest(granted: true)

        let observedAuthorized = await waitUntil {
            manager.authorizationStatus == .authorized
        }
        XCTAssertTrue(observedAuthorized)
        XCTAssertNil(manager.lastErrorMessage)
    }

    func testDeliveryUsesOneLanguageWhenPreferenceChangesDuringStatusQuery() async throws {
        let client = NotificationCenterClientStub(status: .authorized)
        let manager = NotificationManager(client: client)
        let observedInitialStatus = await waitUntil {
            manager.authorizationStatus == .authorized
        }
        XCTAssertTrue(observedInitialStatus)

        client.suspendNextAuthorizationStatusQuery()
        var deliveryResult: Bool?
        manager.deliverReminder(
            body: "到活动时间了。",
            soundEnabled: false
        ) { deliveryResult = $0 }
        let observedPendingQuery = await waitUntil { client.hasPendingStatusQuery }
        XCTAssertTrue(observedPendingQuery)

        manager.setLanguage(.english)
        client.completeStatusQuery()

        let observedDelivery = await waitUntil { deliveryResult != nil }
        XCTAssertTrue(observedDelivery)
        XCTAssertEqual(deliveryResult, true)
        let request = try XCTUnwrap(client.addedRequests.last)
        XCTAssertEqual(request.content.title, "SitRight 坐正")
        XCTAssertEqual(request.content.subtitle, "活动提醒")
        XCTAssertEqual(request.content.body, "到活动时间了。")
        XCTAssertEqual(
            request.content.categoryIdentifier,
            NotificationManager.reminderCategoryIdentifier
        )
        let actions = try XCTUnwrap(client.categories.first {
            $0.identifier == request.content.categoryIdentifier
        }?.actions)
        XCTAssertEqual(actions.map(\.title), [
            "开始 1 分钟活动",
            "延后 5 分钟"
        ])
    }

    func testChangingLanguageRendersExistingPermissionErrorInNewLanguage() async {
        let client = NotificationCenterClientStub(status: .denied)
        let manager = NotificationManager(client: client)
        let observedDenied = await waitUntil {
            manager.authorizationStatus == .denied
        }
        XCTAssertTrue(observedDenied)
        XCTAssertEqual(manager.lastErrorMessage, "系统通知权限已关闭")
        let authorizationQueryCount = client.authorizationStatusCallCount

        manager.setLanguage(.english)

        XCTAssertEqual(
            manager.lastErrorMessage,
            "System notification permission is off"
        )
        XCTAssertEqual(client.authorizationStatusCallCount, authorizationQueryCount)
    }

    func testEnglishNotificationFailuresDoNotExposeChineseSystemDetails() async {
        let chineseError = NSError(
            domain: "NotificationManagerTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "系统拒绝了请求"]
        )
        let client = NotificationCenterClientStub(status: .authorized)
        client.addError = chineseError
        let manager = NotificationManager(client: client, language: .english)
        let observedInitialStatus = await waitUntil {
            manager.authorizationStatus == .authorized
        }
        XCTAssertTrue(observedInitialStatus)

        var deliveryResult: Bool?
        manager.deliverReminder(body: "Time to move", soundEnabled: false) {
            deliveryResult = $0
        }
        let observedDelivery = await waitUntil { deliveryResult != nil }

        XCTAssertTrue(observedDelivery)
        XCTAssertEqual(deliveryResult, false)
        XCTAssertEqual(
            manager.lastErrorMessage,
            "Notification delivery failed: Please try again"
        )
        XCTAssertFalse(manager.lastErrorMessage?.contains("系统") ?? true)

        let authorizationClient = NotificationCenterClientStub(status: .notDetermined)
        authorizationClient.requestAuthorizationError = chineseError
        let authorizationManager = NotificationManager(
            client: authorizationClient,
            language: .english
        )
        authorizationManager.requestAuthorizationIfNeeded()
        let observedAuthorizationFailure = await waitUntil {
            authorizationManager.lastErrorMessage != nil
        }
        XCTAssertTrue(observedAuthorizationFailure)
        XCTAssertEqual(
            authorizationManager.lastErrorMessage,
            "Notification authorization failed: Please try again"
        )
        XCTAssertFalse(authorizationManager.lastErrorMessage?.contains("系统") ?? true)
    }

    func testChineseNotificationFailureDoesNotExposeEnglishSystemDetail() async {
        let englishError = NSError(
            domain: "NotificationManagerTests",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "The request was denied"]
        )
        let client = NotificationCenterClientStub(status: .authorized)
        client.addError = englishError
        let manager = NotificationManager(
            client: client,
            language: .simplifiedChinese
        )
        let observedInitialStatus = await waitUntil {
            manager.authorizationStatus == .authorized
        }
        XCTAssertTrue(observedInitialStatus)

        var deliveryResult: Bool?
        manager.deliverReminder(body: "该活动了", soundEnabled: false) {
            deliveryResult = $0
        }
        let observedDelivery = await waitUntil { deliveryResult != nil }

        XCTAssertTrue(observedDelivery)
        XCTAssertEqual(deliveryResult, false)
        XCTAssertEqual(manager.lastErrorMessage, "通知发送失败：请重试")
        XCTAssertFalse(manager.lastErrorMessage?.contains("request") ?? true)
    }

    func testReminderWithoutSnoozeKeepsStartActivity() async throws {
        let client = NotificationCenterClientStub(status: .authorized)
        let manager = NotificationManager(client: client, language: .english)
        var result: Bool?
        manager.deliverReminder(cycleID: UUID(), body: "Break", soundEnabled: false, allowsSnooze: false) {
            result = $0
        }
        let finished = await waitUntil { result != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(result, true)
        let request = try XCTUnwrap(client.addedRequests.last)
        let category = try XCTUnwrap(client.categories.first { $0.identifier == request.content.categoryIdentifier })
        XCTAssertEqual(category.actions.map(\.identifier), [NotificationManager.startActionIdentifier])
    }

    func testAutomaticNotificationChecksEligibilityAfterPermissionQuery() async {
        let client = NotificationCenterClientStub(status: .authorized)
        let manager = NotificationManager(client: client)
        let authorized = await waitUntil { manager.authorizationStatus == .authorized }
        XCTAssertTrue(authorized)
        client.suspendNextAuthorizationStatusQuery()
        var canEnqueue = true
        var result: ReminderNotificationSubmission?
        manager.deliverReminder(
            cycleID: UUID(), body: "Break", soundEnabled: false,
            allowsSnooze: true, delivery: .initial, shouldEnqueue: { canEnqueue }
        ) { result = $0 }
        let checkingPermission = await waitUntil { client.hasPendingStatusQuery }
        XCTAssertTrue(checkingPermission)
        canEnqueue = false
        client.completeStatusQuery()

        let deferred = await waitUntil { result == .deferred }
        XCTAssertTrue(deferred)
        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testCancelingInitialDeliveryPreservesSnoozedDeliveryIdentifier() async throws {
        let client = NotificationCenterClientStub(status: .authorized)
        let manager = NotificationManager(client: client)
        let cycleID = UUID()
        manager.deliverReminder(cycleID: cycleID, body: "First", soundEnabled: false) { _ in }
        manager.deliverReminder(
            cycleID: cycleID, body: "After snooze", soundEnabled: false,
            allowsSnooze: false, delivery: .afterSnooze
        ) { _ in }
        let delivered = await waitUntil { client.addedRequests.count == 2 }
        XCTAssertTrue(delivered)

        let first = try XCTUnwrap(client.addedRequests.first { $0.content.body == "First" })
        let snoozed = try XCTUnwrap(client.addedRequests.first { $0.content.body == "After snooze" })
        XCTAssertNotEqual(first.identifier, snoozed.identifier)
        XCTAssertEqual(snoozed.content.userInfo[NotificationManager.cycleIDUserInfoKey] as? String, cycleID.uuidString)
        manager.cancelReminder(cycleID: cycleID, delivery: .initial)
        XCTAssertEqual(client.removedDeliveredRequests, [first.identifier])
        manager.cancelReminder(cycleID: cycleID)
        XCTAssertEqual(Set(client.removedDeliveredRequests), [first.identifier, snoozed.identifier])
    }

    func testTestNotificationHasNoReminderActionsOrCycle() async throws {
        let client = NotificationCenterClientStub(status: .authorized)
        let manager = NotificationManager(client: client, language: .english)
        var result: Bool?
        manager.sendTestNotification(soundEnabled: false) { result = $0 }
        let finished = await waitUntil { result != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(result, true)
        let request = try XCTUnwrap(client.addedRequests.last)
        XCTAssertEqual(request.identifier, "sitright-test-notification")
        XCTAssertEqual(request.content.subtitle, "Test reminder")
        XCTAssertTrue(request.content.categoryIdentifier.isEmpty)
        XCTAssertTrue(request.content.userInfo.isEmpty)
        XCTAssertNil(request.content.sound)
    }

    func testTestNotificationSharesInFlightStartupAuthorization() async throws {
        let client = NotificationCenterClientStub(status: .notDetermined)
        let manager = NotificationManager(client: client)
        manager.requestAuthorizationIfNeeded()
        let started = await waitUntil { client.hasPendingAuthorizationRequest }
        XCTAssertTrue(started)

        var result: Bool?
        manager.sendTestNotification(soundEnabled: false) { result = $0 }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(client.authorizationRequestCount, 1)
        XCTAssertTrue(client.addedRequests.isEmpty)
        client.completeAuthorizationRequest(granted: true)

        let completed = await waitUntil { result == true }
        XCTAssertTrue(completed)
        XCTAssertEqual(manager.authorizationStatus, .authorized)
        XCTAssertEqual(client.authorizationRequestCount, 1)
        XCTAssertEqual(client.addedRequests.count, 1)
    }

    func testDeniedTestNotificationDoesNotReachSystemQueue() async {
        let client = NotificationCenterClientStub(status: .denied)
        let manager = NotificationManager(client: client)
        var result: Bool?
        manager.sendTestNotification(soundEnabled: true) { result = $0 }
        let finished = await waitUntil { result != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(result, false)
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertFalse(manager.canDeliverNotifications)
    }

    private func waitUntil(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }
}

@MainActor
private final class NotificationCenterClientStub: NotificationCenterClient {
    var status: UNAuthorizationStatus
    private(set) var didSetDelegate = false
    private(set) var categories: Set<UNNotificationCategory> = []
    private(set) var authorizationStatusCallCount = 0
    private(set) var authorizationRequestCount = 0
    private var authorizationContinuation: CheckedContinuation<Bool, Never>?
    private var statusContinuation: CheckedContinuation<UNAuthorizationStatus, Never>?
    private var shouldSuspendNextStatusQuery = false
    private(set) var addedRequests: [UNNotificationRequest] = []
    private(set) var removedDeliveredRequests: [String] = []
    var requestAuthorizationError: Error?
    var addError: Error?

    var hasPendingAuthorizationRequest: Bool {
        authorizationContinuation != nil
    }

    var hasPendingStatusQuery: Bool {
        statusContinuation != nil
    }

    init(status: UNAuthorizationStatus) {
        self.status = status
    }

    func setDelegate(_ delegate: (any UNUserNotificationCenterDelegate)?) {
        didSetDelegate = delegate != nil
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        authorizationStatusCallCount += 1
        if shouldSuspendNextStatusQuery {
            shouldSuspendNextStatusQuery = false
            return await withCheckedContinuation { continuation in
                statusContinuation = continuation
            }
        }
        return status
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationRequestCount += 1
        if let requestAuthorizationError {
            throw requestAuthorizationError
        }
        let granted = await withCheckedContinuation { continuation in
            authorizationContinuation = continuation
        }
        status = granted ? .authorized : .denied
        return granted
    }

    func completeAuthorizationRequest(granted: Bool) {
        let continuation = authorizationContinuation
        authorizationContinuation = nil
        continuation?.resume(returning: granted)
    }

    func add(_ request: UNNotificationRequest) async throws {
        if let addError {
            throw addError
        }
        addedRequests.append(request)
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removedDeliveredRequests.append(contentsOf: identifiers)
    }

    func suspendNextAuthorizationStatusQuery() {
        shouldSuspendNextStatusQuery = true
    }

    func completeStatusQuery() {
        let continuation = statusContinuation
        statusContinuation = nil
        continuation?.resume(returning: status)
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        self.categories = categories
    }
}

final class ReminderAccessibilityTests: XCTestCase {
    func testRunningCountdownIsIncludedWhenVisible() {
        XCTAssertEqual(
            ReminderAccessibility.statusText(
                statusText: "坐姿提醒中",
                countdownText: "04:32",
                state: .running,
                showsCountdown: true
            ),
            "坐姿提醒中，剩余 04:32"
        )
    }

    func testHiddenCountdownIsNotIncluded() {
        XCTAssertEqual(
            ReminderAccessibility.statusText(
                statusText: "坐姿提醒中",
                countdownText: "04:32",
                state: .running,
                showsCountdown: false
            ),
            "坐姿提醒中"
        )
    }

    func testPausedStateDoesNotIncludeCountdown() {
        XCTAssertEqual(
            ReminderAccessibility.statusText(
                statusText: "已暂停",
                countdownText: "04:32",
                state: .paused(until: nil),
                showsCountdown: true
            ),
            "已暂停"
        )
    }
}
