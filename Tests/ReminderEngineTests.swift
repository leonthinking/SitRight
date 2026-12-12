import XCTest
@testable import SitRight

@MainActor
final class ReminderEngineTests: XCTestCase {
    func testCancellingPromptedGuideSkipsOnceAndWaitsForNextInterval() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.engine.startActivity()
        harness.advance(by: 10)
        harness.presenter.send(.dismissed)

        XCTAssertNil(harness.engine.activeReminderCycle)
        XCTAssertEqual(harness.statsStore.today.skippedCount, 1)
        XCTAssertEqual(harness.statsStore.today.completedCount, 0)
        XCTAssertEqual(harness.engine.nextReminderAt, harness.clock.now.addingTimeInterval(300))
        harness.advance(by: 299)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        harness.advance(by: 1)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 2)
    }

    func testUnwritableHistoryEndsGuideWithoutSuccessOrOverwritingFiles() throws {
        for prompted in [false, true] {
            let harness = makeHarness()
            defer { harness.cleanup() }
            if prompted {
                try harness.triggerReminder()
            } else {
                harness.start()
            }
            harness.engine.startActivity()
            XCTAssertEqual(harness.engine.phase, .guiding)
            let files = [ActivityHistoryStore.fileName, ActivityHistoryStore.backupFileName]
                .map { harness.storageDirectory.appendingPathComponent($0) }
            let invalid = Data("unreadable-history".utf8)
            for file in files { try invalid.write(to: file) }
            let dismissedBefore = harness.presenter.dismissedCount

            harness.advance(by: ReminderTiming.guidedActivityDuration)
            XCTAssertNotEqual(harness.engine.phase, .guiding)
            XCTAssertNil(harness.engine.activeReminderCycle)
            XCTAssertNotNil(harness.statsStore.lastErrorMessage)
            harness.advance(by: 1)
            XCTAssertEqual(harness.presenter.dismissedCount, dismissedBefore + 1)
            XCTAssertTrue(harness.presenter.completionMessages.isEmpty)
            XCTAssertEqual(harness.statsStore.today.completedCount, 0)
            for file in files { XCTAssertEqual(try Data(contentsOf: file), invalid) }
        }
    }

    func testExternallySettledGuideExitsAndPreservesOtherWritersOutcome() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.engine.startActivity()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        _ = try ActivityHistoryStore.resolveReminderCycle(
            id: cycleID, outcome: .expired, at: harness.clock.now,
            storageDirectory: harness.storageDirectory
        )
        harness.advance(by: ReminderTiming.guidedActivityDuration)
        harness.advance(by: 1)
        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertNil(harness.engine.activeReminderCycle)
        XCTAssertTrue(harness.presenter.completionMessages.isEmpty)
        XCTAssertEqual(harness.statsStore.today.completedCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderCycles.first?.outcome, .expired)
    }

    func testRecoveringPreGuideBackupDoesNotStrandAnUnownedPendingCycle() throws {
        enum RecoveryPath: CaseIterable { case direct, afterSleep, widgetRead }
        for path in RecoveryPath.allCases {
            let harness = makeHarness()
            defer { harness.cleanup() }
            try harness.triggerReminder()
            harness.engine.startActivity()
            try Data("damaged".utf8).write(
                to: harness.storageDirectory.appendingPathComponent(ActivityHistoryStore.fileName)
            )
            if path == .afterSleep {
                harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
                harness.advance(by: 20)
                harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
            } else if path == .widgetRead {
                _ = ActivityHistoryStore.loadForDisplay(storageDirectory: harness.storageDirectory)
            }
            harness.advance(by: ReminderTiming.guidedActivityDuration)
            if path != .widgetRead {
                XCTAssertEqual(harness.statsStore.lastErrorMessage, "活动记录已从备份恢复")
            }
            XCTAssertEqual(harness.statsStore.today.completedCount, 0)
            XCTAssertEqual(harness.statsStore.today.reminderCycles.first?.outcome, .expired)
            XCTAssertNil(try ActivityHistoryStore.latestPendingCycle(storageDirectory: harness.storageDirectory))
            XCTAssertTrue(harness.engine.canRecordManualActivity)
            XCTAssertTrue(harness.presenter.completionMessages.isEmpty)
        }
    }

    func testCancellingSuspendedGuideCannotSkipAnotherWritersReminder() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.engine.startActivity()
        let originalID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.advance(by: 20)
        _ = try ActivityHistoryStore.resolveReminderCycle(
            id: originalID, outcome: .expired, at: harness.clock.now,
            storageDirectory: harness.storageDirectory
        )
        let otherID = UUID()
        _ = try ActivityHistoryStore.beginReminderCycle(
            id: otherID, at: harness.clock.now, storageDirectory: harness.storageDirectory
        )
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        harness.presenter.send(.dismissed)
        let latest = try ActivityHistoryStore.latestPendingCycle(storageDirectory: harness.storageDirectory)
        XCTAssertEqual(latest?.id, otherID)
        XCTAssertEqual(harness.statsStore.today.skippedCount, 0)
    }

    func testReminderStartsAfterAccumulatingEligibleThreshold() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()

        harness.advance(by: 5 * 60 - 1)
        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.presenter.presentedCount, 0)

        harness.advance(by: 1)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.presenter.presentedCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(
            harness.engine.activeReminderCycle?.responseDeadline,
            harness.clock.now.addingTimeInterval(ReminderTiming.responseWindow)
        )
    }

    func testAutomaticReminderWaitsForFiveSecondsOfIdleBeforeStartingResponseWindow() throws {
        let harness = makeHarness { $0.notificationsEnabled = true }
        defer { harness.cleanup() }
        harness.clock.inputIdleDuration = 0
        try harness.triggerReminder()

        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        XCTAssertEqual(harness.engine.state, .due)
        XCTAssertNil(harness.engine.nextReminderAt)
        XCTAssertTrue(harness.engine.canRecordManualActivity)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        XCTAssertEqual(harness.presenter.presentedCount, 0)

        harness.clock.inputIdleDuration = 4.99
        harness.advance(by: 4)
        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        harness.clock.inputIdleDuration = 5
        harness.advance(by: 1)

        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(
            harness.engine.nextReminderAt,
            harness.clock.now.addingTimeInterval(ReminderTiming.responseWindow)
        )
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        harness.advance(by: 1)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
        XCTAssertEqual(harness.presenter.presentedCount, 1)
    }

    func testAutomaticReminderStaysInMenuBarAtSixtySecondBoundary() throws {
        let harness = makeHarness { $0.notificationsEnabled = true }
        defer { harness.cleanup() }
        harness.clock.inputIdleDuration = 0
        try harness.triggerReminder()
        harness.advance(by: 59)
        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        harness.clock.inputIdleDuration = 5
        harness.advance(by: 1)

        XCTAssertEqual(harness.engine.phase, .menuBarOnly)
        XCTAssertEqual(harness.engine.state, .due)
        XCTAssertTrue(harness.engine.canRecordManualActivity)
        harness.advance(by: 30)
        XCTAssertEqual(harness.engine.phase, .menuBarOnly)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        XCTAssertEqual(harness.presenter.presentedCount, 0)

        let next = try XCTUnwrap(harness.engine.nextReminderAt)
        harness.move(to: next)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testSnoozedReminderWaitsAndCanBeStartedFromTheMenuDuringWait() throws {
        let harness = makeHarness { $0.notificationsEnabled = true }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        harness.engine.snooze()
        harness.clock.inputIdleDuration = 0
        harness.advance(by: ReminderTiming.snoozeDuration)

        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
        XCTAssertTrue(harness.engine.canStartWaitingSnoozedBreak)
        XCTAssertNil(harness.engine.nextReminderAt)

        harness.engine.startActivity()
        XCTAssertEqual(harness.engine.phase, .guiding)
        harness.advance(by: ReminderTiming.guidedActivityDuration)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
        XCTAssertEqual(harness.notificationManager.cancelledCycleIDs.last, cycleID)
    }

    func testSnoozedReminderTimesOutWhenIdleCannotBeRead() throws {
        let harness = makeHarness {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.engine.snooze()
        harness.clock.inputIdleDuration = nil
        harness.advance(by: ReminderTiming.snoozeDuration + 60)

        XCTAssertEqual(harness.engine.phase, .menuBarOnly)
        XCTAssertNil(harness.engine.activeReminderCycle)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
    }

    func testPausedWhileWaitingForIdleDoesNotDeliverTheOldReminder() throws {
        let harness = makeHarness { $0.notificationsEnabled = true }
        defer { harness.cleanup() }
        harness.clock.inputIdleDuration = 0
        try harness.triggerReminder()
        harness.advance(by: 20)
        harness.engine.pause()
        harness.clock.inputIdleDuration = 5
        harness.advance(by: 45)

        XCTAssertEqual(harness.engine.phase, .paused)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        XCTAssertEqual(harness.presenter.presentedCount, 0)

        harness.engine.resume()
        harness.advance(by: 60)
        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testAutomaticNotificationDefersIfTypingResumesDuringPermissionCheck() throws {
        let harness = makeHarness {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        harness.notificationManager.defersEnqueue = true
        try harness.triggerReminder()
        harness.clock.inputIdleDuration = 0
        harness.advance(by: 20)
        harness.notificationManager.finishDeferredEnqueue()

        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)

        harness.notificationManager.defersEnqueue = false
        harness.clock.inputIdleDuration = 5
        harness.advance(by: 5)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
    }

    func testAutomaticNotificationDoesNotEnqueueAfterWaitDeadline() throws {
        let harness = makeHarness {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        harness.clock.inputIdleDuration = 0
        try harness.triggerReminder()
        harness.clock.inputIdleDuration = 5
        harness.notificationManager.defersEnqueue = true
        harness.advance(by: 59)
        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        harness.advance(by: 1)
        harness.notificationManager.finishDeferredEnqueue()

        XCTAssertEqual(harness.engine.phase, .menuBarOnly)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testManualBreakDuringPermissionCheckCancelsThePendingNotification() throws {
        let harness = makeHarness {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        harness.notificationManager.defersEnqueue = true
        try harness.triggerReminder()

        XCTAssertTrue(harness.engine.canRecordManualActivity)
        harness.engine.recordManualActivity()
        harness.notificationManager.finishDeferredEnqueue()

        XCTAssertEqual(harness.engine.phase, .guiding)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testInitialPopupCompanionCannotEnqueueDuringSnoozedResponse() throws {
        let harness = makeHarness { $0.notificationsEnabled = true }
        defer { harness.cleanup() }
        harness.notificationManager.defersEnqueue = true
        try harness.triggerReminder()
        harness.engine.snooze()
        harness.advance(by: ReminderTiming.snoozeDuration)
        XCTAssertEqual(harness.presenter.presentedCount, 2)

        harness.notificationManager.finishDeferredEnqueue()
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        harness.notificationManager.finishDeferredEnqueue()
        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testRestartKeepsTheWaitDeadlineAndMenuBarOnlyRound() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let first = makeHarness(storageDirectory: directory, defaults: defaults)
        defer { first.cleanup() }
        first.clock.inputIdleDuration = 0
        try first.triggerReminder()
        first.advance(by: 50)

        let restarted = makeHarness(storageDirectory: directory, defaults: defaults, date: first.clock.now)
        restarted.start()
        XCTAssertEqual(restarted.engine.phase, .waitingForIdle)
        restarted.advance(by: 10)
        XCTAssertEqual(restarted.engine.phase, .menuBarOnly)
        XCTAssertEqual(restarted.presenter.presentedCount, 0)

        let restartedAgain = makeHarness(
            storageDirectory: directory, defaults: defaults, date: restarted.clock.now.addingTimeInterval(1)
        )
        restartedAgain.start()
        XCTAssertEqual(restartedAgain.engine.phase, .menuBarOnly)
        XCTAssertEqual(restartedAgain.statsStore.today.reminderOpportunityCount, 0)
    }

    func testPendingIdleWaitFromBeforeLunchIsDiscardedOnRestart() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let configure: (inout AppSettings) -> Void = {
            $0.intervalMinutes = 50
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
            $0.lunchPauseEnabled = true
            $0.lunchStartMinutes = 12 * 60
            $0.lunchEndMinutes = 13 * 60 + 30
        }
        let morning = makeHarness(
            storageDirectory: directory,
            defaults: defaults,
            date: try makeLocalDate(hour: 10, minute: 50),
            configure: configure
        )
        defer { morning.cleanup() }
        morning.clock.inputIdleDuration = 0
        try morning.triggerReminder()
        XCTAssertEqual(morning.engine.phase, .waitingForIdle)

        let afternoon = makeHarness(
            storageDirectory: directory,
            defaults: defaults,
            date: try makeLocalDate(hour: 13, minute: 30),
            configure: configure
        )
        afternoon.start()
        afternoon.advance(by: 1)
        XCTAssertEqual(afternoon.engine.phase, .accumulating)
        XCTAssertEqual(afternoon.engine.nextReminderAt, try makeLocalDate(hour: 14, minute: 20))
        XCTAssertEqual(afternoon.presenter.presentedCount, 0)
    }

    func testPromptedActivityCountsOnlyAfterFullSixtySecondGuide() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()

        harness.presenter.send(.completed)
        XCTAssertEqual(harness.engine.phase, .guiding)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)

        harness.advance(by: 59)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.engine.phase, .guiding)

        harness.advance(by: 1)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 1)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 1)
        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.reminderResponse.celebrationText(
                language: .systemDefault
            )
        )
        XCTAssertEqual(
            harness.presenter.completionMessages,
            [ActivityGuideCompletionOutcome.reminderResponse.celebrationText(
                language: .systemDefault
            )]
        )
    }

    func testPausingDuringGuideAbortsItAndAllowsAnotherActivity() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()

        harness.engine.startActivity()
        harness.advance(by: 20)
        harness.engine.pause(minutes: 1)
        XCTAssertNotEqual(harness.engine.phase, .guiding)
        XCTAssertTrue(harness.engine.guideElapsedSeconds == 0)

        harness.advance(by: 60)
        harness.engine.resume()
        XCTAssertTrue(harness.engine.canRecordManualActivity)
    }

    func testProactiveGuideCountsTowardGoalButNotReminderResponse() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()

        harness.engine.startActivity()
        harness.advance(by: 60)

        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testEarlyProactiveGuidePreservesOriginalReminderWhileCadenceContinues() throws {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        let originalReminderAt = try XCTUnwrap(harness.engine.nextReminderAt)
        harness.advance(by: 5 * 60)

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 6 * 60)
        XCTAssertEqual(harness.engine.nextReminderAt, originalReminderAt)
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.proactivePreservingCadence.celebrationText(
                language: .systemDefault
            )
        )
        XCTAssertEqual(
            harness.presenter.completionMessages,
            [ActivityGuideCompletionOutcome.proactivePreservingCadence.celebrationText(
                language: .systemDefault
            )]
        )
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)

        let snapshot = WidgetSnapshotStore.load(storageDirectory: harness.storageDirectory)
        XCTAssertEqual(snapshot.nextReminderAt, originalReminderAt)
        XCTAssertEqual(snapshot.accumulatedEligibleSeconds, 6 * 60)
        XCTAssertEqual(snapshot.qualifiedProactiveCount, 1)
    }

    func testOffHoursManualActivityRequiresFullGuideAndPreservesSchedule() throws {
        let dates = try [
            makeLocalDate(hour: 8, minute: 30),
            makeLocalDate(hour: 12, minute: 30),
            makeLocalDate(hour: 18, minute: 30),
            makeLocalDate(day: 4, hour: 10, minute: 0)
        ]
        for date in dates {
            let harness = makeHarness(date: date) { settings in
                settings.intervalMinutes = 45
                settings.workdaysOnly = true
                settings.workStartMinutes = 9 * 60
                settings.workEndMinutes = 18 * 60
                settings.lunchPauseEnabled = true
                settings.lunchStartMinutes = 12 * 60
                settings.lunchEndMinutes = 13 * 60
            }
            defer { harness.cleanup() }
            harness.start()
            let nextReminder = try XCTUnwrap(harness.engine.nextReminderAt)
            XCTAssertEqual(harness.engine.state, .outsideHours)
            XCTAssertTrue(harness.engine.canRecordManualActivity)
            XCTAssertEqual(
                MenuPanelPresentation(engine: harness.engine).actionMode,
                .outsideHours(canRecordManualActivity: true)
            )

            harness.engine.recordManualActivity()
            harness.engine.recordManualActivity()
            XCTAssertEqual(harness.presenter.presentedCount, 1)
            XCTAssertEqual(harness.engine.phase, .guiding)
            XCTAssertFalse(harness.engine.canRecordManualActivity)
            XCTAssertEqual(MenuPanelPresentation(engine: harness.engine).actionMode, .guiding)
            harness.advance(by: 59)
            XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
            harness.advance(by: 1)

            XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
            XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 1)
            XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
            XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
            XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
            XCTAssertEqual(harness.engine.state, .outsideHours)
            XCTAssertEqual(harness.engine.nextReminderAt, nextReminder)
            XCTAssertTrue(harness.engine.canRecordManualActivity)
            XCTAssertEqual(
                harness.presenter.completionMessages,
                [ActivityGuideCompletionOutcome.proactiveFollowingSchedule
                    .celebrationText(language: .systemDefault)]
            )
            let snapshot = WidgetSnapshotStore.load(storageDirectory: harness.storageDirectory)
            XCTAssertEqual(snapshot.qualifiedProactiveCount, 1)
            XCTAssertEqual(snapshot.nextReminderAt, nextReminder)
            harness.advance(by: 1)
            XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        }
    }

    func testCancellingOffHoursActivityDoesNotScoreOrChangeNextReminder() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 19, minute: 0)) {
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        let nextReminder = harness.engine.nextReminderAt
        harness.engine.recordManualActivity()
        harness.advance(by: 20)
        harness.presenter.send(.dismissed)
        harness.advance(by: 60)

        XCTAssertEqual(harness.engine.state, .outsideHours)
        XCTAssertTrue(harness.engine.canRecordManualActivity)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.engine.nextReminderAt, nextReminder)
        XCTAssertTrue(harness.presenter.completionMessages.isEmpty)
    }

    func testOffHoursGuideCrossingWorkStartOnlyAdvancesEligibleCadence() throws {
        let start = try makeLocalDate(hour: 8, minute: 59).addingTimeInterval(30)
        let harness = makeHarness(date: start) {
            $0.intervalMinutes = 45
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        let nextReminder = harness.engine.nextReminderAt
        harness.engine.recordManualActivity()
        harness.advance(by: 30)
        harness.advance(by: 30)

        XCTAssertEqual(harness.engine.state, .running)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 30)
        XCTAssertEqual(harness.engine.nextReminderAt, nextReminder)
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testOffHoursActivityStillRespectsExplicitPauseAndDisable() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 19, minute: 0)) {
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        harness.engine.pause()
        XCTAssertFalse(harness.engine.canRecordManualActivity)
        harness.engine.recordManualActivity()
        XCTAssertEqual(harness.engine.state, .paused(until: nil))
        XCTAssertEqual(harness.presenter.presentedCount, 0)

        harness.engine.resume()
        XCTAssertTrue(harness.engine.canRecordManualActivity)
        harness.settingsStore.update { $0.remindersEnabled = false }
        XCTAssertFalse(harness.engine.canRecordManualActivity)
        harness.engine.recordManualActivity()
        XCTAssertEqual(harness.engine.state, .disabled)
        XCTAssertEqual(harness.presenter.presentedCount, 0)
    }

    func testProactiveGuideDoesNotRewriteWidgetSnapshotEveryTick() throws {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        harness.engine.startActivity()
        let snapshotURL = harness.storageDirectory.appendingPathComponent(
            WidgetSnapshotStore.fileName
        )
        let snapshotAtGuideStart = try Data(contentsOf: snapshotURL)

        harness.advance(by: 30)

        XCTAssertEqual(
            try Data(contentsOf: snapshotURL),
            snapshotAtGuideStart
        )
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 30)

        harness.advance(by: 30)

        XCTAssertNotEqual(
            try Data(contentsOf: snapshotURL),
            snapshotAtGuideStart
        )
        let completedSnapshot = WidgetSnapshotStore.load(
            storageDirectory: harness.storageDirectory
        )
        XCTAssertEqual(completedSnapshot.accumulatedEligibleSeconds, 60)
        XCTAssertEqual(completedSnapshot.qualifiedProactiveCount, 1)
    }

    func testProactiveGuideJustOutsideProtectionWindowPreservesCadence() throws {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        let originalReminderAt = try XCTUnwrap(harness.engine.nextReminderAt)
        harness.advance(by: 33 * 60 + 59)

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.remainingInterval, 10 * 60 + 1)
        XCTAssertEqual(harness.engine.nextReminderAt, originalReminderAt)
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.proactivePreservingCadence.celebrationText(
                language: .systemDefault
            )
        )
    }

    func testProactiveGuideAtProtectionBoundarySatisfiesUpcomingReminder() {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 34 * 60)

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.remainingInterval, 45 * 60)
        XCTAssertEqual(
            harness.engine.nextReminderAt,
            harness.clock.now.addingTimeInterval(45 * 60)
        )
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.proactiveSatisfyingUpcomingReminder.celebrationText(
                language: .systemDefault
            )
        )
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
    }

    func testProactiveGuideInsideProtectionWindowSatisfiesUpcomingReminder() {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 34 * 60 + 1)

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.remainingInterval, 45 * 60)
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.proactiveSatisfyingUpcomingReminder.celebrationText(
                language: .systemDefault
            )
        )
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testCancellingProactiveGuideDoesNotScoreOrResetAndDueReminderStillFires() {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 44 * 60 + 50)

        harness.engine.startActivity()
        harness.advance(by: 20)
        harness.presenter.send(.dismissed)

        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 45 * 60)
        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertEqual(harness.engine.nextReminderAt, harness.clock.now)

        harness.advance(by: 1)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.presenter.presentedCount, 2)
    }

    func testGuideStartedBeforeDeadlineCanFinishAfterDeadline() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)

        harness.move(to: deadline.addingTimeInterval(-1))
        harness.engine.startActivity()
        harness.move(to: deadline.addingTimeInterval(59))

        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 1)
        XCTAssertEqual(harness.engine.phase, .accumulating)
    }

    func testUnansweredOpportunityExpiresWithoutResettingActivityClock() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)

        harness.move(to: deadline.addingTimeInterval(1))

        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertNil(harness.engine.activeReminderCycle)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 5 * 60)
        XCTAssertEqual(harness.engine.opportunityCooldownSeconds, 5 * 60)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
    }

    func testExpiredOpportunityCreatesNewOpportunityAfterEligibleCooldown() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)
        harness.move(to: deadline.addingTimeInterval(1))

        harness.advance(by: 5 * 60)

        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 2)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
    }

    func testProactiveGuideCompletionDuringOverdueCooldownSatisfiesUpcomingReminder() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)
        harness.move(to: deadline.addingTimeInterval(1))

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.opportunityCooldownSeconds, 0)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
        XCTAssertEqual(
            harness.engine.nextReminderAt,
            harness.clock.now.addingTimeInterval(5 * 60)
        )
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
    }

    func testCancellingProactiveGuideContinuesOverdueCooldownAndWidgetDeadline() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)
        harness.move(to: deadline.addingTimeInterval(1))

        harness.engine.startActivity()
        harness.advance(by: 30)
        harness.presenter.send(.dismissed)

        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertEqual(harness.engine.opportunityCooldownSeconds, 4 * 60 + 30)
        XCTAssertEqual(
            harness.engine.nextReminderAt,
            harness.clock.now.addingTimeInterval(4 * 60 + 30)
        )
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)

        let snapshot = WidgetSnapshotStore.load(
            storageDirectory: harness.storageDirectory
        )
        XCTAssertEqual(snapshot.nextReminderAt, harness.engine.nextReminderAt)
        XCTAssertEqual(snapshot.accumulatedEligibleSeconds, 5 * 60)
    }

    func testRestartDuringProactiveGuideRestoresAdvancedOverdueCooldown() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let first = makeHarness(storageDirectory: directory, defaults: defaults)
        try first.triggerReminder()
        let deadline = try XCTUnwrap(first.engine.activeReminderCycle?.responseDeadline)
        first.move(to: deadline.addingTimeInterval(1))
        first.engine.startActivity()
        first.advance(by: 30)

        let restartDate = first.clock.now.addingTimeInterval(2)
        let restarted = makeHarness(
            storageDirectory: directory,
            defaults: defaults,
            date: restartDate
        )
        restarted.start()

        XCTAssertNotEqual(restarted.engine.phase, .guiding)
        XCTAssertEqual(restarted.engine.phase, .overdue)
        XCTAssertEqual(restarted.engine.opportunityCooldownSeconds, 4 * 60 + 30)
        XCTAssertEqual(
            restarted.engine.nextReminderAt,
            restartDate.addingTimeInterval(4 * 60 + 30)
        )
        XCTAssertEqual(restarted.statsStore.today.dailyGoalActivityCount, 0)
        restarted.cleanup()
    }

    func testSnoozeCanBeUsedOnlyOnceAndGetsFreshResponseWindow() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        let snoozeActionAt = harness.clock.now

        harness.engine.snooze()
        let snoozedUntil = snoozeActionAt.addingTimeInterval(ReminderTiming.snoozeDuration)
        XCTAssertEqual(harness.engine.phase, .snoozed)
        XCTAssertEqual(harness.engine.activeReminderCycle?.snoozeCount, 1)
        XCTAssertEqual(harness.engine.activeReminderCycle?.snoozedUntil, snoozedUntil)

        harness.engine.snooze()
        XCTAssertEqual(harness.engine.activeReminderCycle?.snoozeCount, 1)

        harness.move(to: snoozedUntil)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.engine.activeReminderCycle?.id, cycleID)
        XCTAssertEqual(
            harness.engine.activeReminderCycle?.responseDeadline,
            snoozedUntil.addingTimeInterval(ReminderTiming.responseWindow)
        )
        XCTAssertFalse(harness.engine.canSnooze)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testStaleAndDuplicateNotificationActionsAreIgnored() throws {
        let harness = makeHarness { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)

        harness.notificationManager.send(.startActivity(cycleID: UUID()))
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)

        harness.notificationManager.send(.startActivity(cycleID: cycleID))
        XCTAssertEqual(harness.engine.phase, .guiding)
        harness.notificationManager.send(.startActivity(cycleID: cycleID))
        harness.advance(by: 60)

        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 1)
        harness.notificationManager.send(.startActivity(cycleID: cycleID))
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 1)
    }

    func testLateNotificationActionAfterResponseDeadlineIsIgnored() throws {
        let harness = makeHarness { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)
        harness.move(to: deadline.addingTimeInterval(1))

        harness.notificationManager.send(.startActivity(cycleID: cycleID))

        XCTAssertNotEqual(harness.engine.phase, .guiding)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
    }

    func testNotificationFailureCreatesNoOpportunityAndDoesNotRetryEveryTick() throws {
        let notifier = StubNotificationManager(results: [false])
        let harness = makeHarness(notificationManager: notifier) { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()

        XCTAssertEqual(notifier.deliveredCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.engine.phase, .overdue)

        for _ in 0..<20 { harness.advance(by: 1) }
        XCTAssertEqual(notifier.deliveredCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testNotificationPermissionRecoveryDeliversOnceWithoutRestart() throws {
        let notifier = StubNotificationManager(results: [false, true])
        notifier.canDeliverNotifications = false
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        for _ in 0..<20 { harness.advance(by: 1) }
        XCTAssertEqual(notifier.deliveredCount, 1)
        XCTAssertEqual(notifier.permissionRefreshCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)

        notifier.canDeliverNotifications = true
        harness.advance(by: 1)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(notifier.deliveredCount, 2)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        harness.advance(by: 10)
        XCTAssertEqual(notifier.deliveredCount, 2)
    }

    func testTransientNotificationFailureRetriesAtMostOncePerMinute() throws {
        let notifier = StubNotificationManager(results: [false, false, true])
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.advance(by: 59)
        XCTAssertEqual(notifier.deliveredCount, 1)
        harness.advance(by: 1)
        XCTAssertEqual(notifier.deliveredCount, 2)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        harness.advance(by: 60)
        XCTAssertEqual(notifier.deliveredCount, 3)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testNotificationAcceptedAfterPausingIsRemovedWithoutRecordingOpportunity() throws {
        let notifier = StubNotificationManager()
        notifier.defersDelivery = true
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.advance(by: 2)
        XCTAssertEqual(harness.engine.phase, .delivering)
        XCTAssertEqual(notifier.deliveredCount, 1)

        harness.engine.pause()
        let cycleID = try XCTUnwrap(notifier.finishDeferredDelivery())

        XCTAssertEqual(notifier.cancelledCycleIDs, [cycleID])
        XCTAssertEqual(harness.engine.phase, .paused)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testNotificationAcceptedAfterTurningOffChannelIsRemovedWithoutRecordingOpportunity() throws {
        let notifier = StubNotificationManager()
        notifier.defersDelivery = true
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.settingsStore.update { $0.notificationsEnabled = false }
        let cycleID = try XCTUnwrap(notifier.finishDeferredDelivery())

        XCTAssertEqual(notifier.cancelledCycleIDs, [cycleID])
        XCTAssertNil(harness.engine.activeReminderCycle)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
    }

    func testDualChannelNotificationAcceptedAfterPausingIsRemoved() throws {
        let notifier = StubNotificationManager()
        notifier.defersDelivery = true
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = true
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        XCTAssertEqual(harness.presenter.presentedCount, 1)

        harness.engine.pause()
        XCTAssertEqual(notifier.finishDeferredDelivery(), cycleID)

        XCTAssertEqual(notifier.cancelledDeliveryKinds, [.initial])
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testDualChannelNotificationAcceptedAfterResponseDeadlineIsRemovedBeforeNextTick() throws {
        let notifier = StubNotificationManager()
        notifier.defersDelivery = true
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = true
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycle = try XCTUnwrap(harness.engine.activeReminderCycle)
        harness.clock.now = try XCTUnwrap(cycle.responseDeadline).addingTimeInterval(1)

        XCTAssertEqual(notifier.finishDeferredDelivery(), cycle.id)

        XCTAssertEqual(notifier.cancelledDeliveryKinds, [.initial])
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testFailedSnoozedNotificationEndsTheSameOpportunityWithoutResponseWindow() throws {
        let notifier = StubNotificationManager(results: [true, false])
        let harness = makeHarness(notificationManager: notifier) {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.engine.snooze()
        XCTAssertEqual(harness.engine.phase, .snoozed)

        harness.advance(by: ReminderTiming.snoozeDuration)

        XCTAssertEqual(notifier.deliveredCount, 2)
        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertNil(harness.engine.activeReminderCycle)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testSnoozedNotificationAcceptedWhileLockedIsRetriedAfterUnlock() throws {
        let harness = makeHarness {
            $0.popupEnabled = false
            $0.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let cycleID = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        harness.engine.snooze()
        harness.notificationManager.defersDelivery = true
        harness.advance(by: ReminderTiming.snoozeDuration)
        XCTAssertEqual(harness.engine.phase, .delivering)
        harness.engine.suspensionDidBegin(.sessionInactive, at: harness.clock.now)

        XCTAssertEqual(harness.notificationManager.finishDeferredDelivery(), cycleID)
        XCTAssertEqual(harness.notificationManager.cancelledDeliveryKinds, [.afterSnooze])
        XCTAssertEqual(harness.engine.phase, .snoozed)

        harness.notificationManager.defersDelivery = false
        harness.clock.now = harness.clock.now.addingTimeInterval(2)
        harness.engine.suspensionDidEnd(.sessionInactive, at: harness.clock.now)

        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.engine.activeReminderCycle?.id, cycleID)
        XCTAssertEqual(harness.notificationManager.deliveredCount, 3)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testExpiredMorningReminderForecastStartsAfterLunch() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 10, minute: 30)) {
            $0.intervalMinutes = 50
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
            $0.lunchPauseEnabled = true
            $0.lunchStartMinutes = 12 * 60
            $0.lunchEndMinutes = 13 * 60 + 30
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        harness.advance(by: ReminderTiming.responseWindow + 1)

        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertEqual(harness.engine.nextReminderAt, try makeLocalDate(hour: 14, minute: 20))
    }

    func testForecastUsesAfternoonBeforeNextBusinessDay() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 11, minute: 30)) {
            $0.intervalMinutes = 50
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
            $0.lunchPauseEnabled = true
            $0.lunchStartMinutes = 12 * 60
            $0.lunchEndMinutes = 13 * 60 + 30
        }
        defer { harness.cleanup() }
        harness.start()
        let expected = try makeLocalDate(hour: 14, minute: 20)
        XCTAssertEqual(harness.engine.nextReminderAt, expected)
        harness.move(to: try makeLocalDate(hour: 12, minute: 0))
        XCTAssertEqual(harness.engine.nextReminderAt, expected)
        harness.move(to: try makeLocalDate(hour: 13, minute: 30))
        harness.move(to: expected)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
    }

    func testFreshForecastDoesNotCountLunchTowardLongInterval() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 11, minute: 30)) {
            $0.intervalMinutes = 240
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
            $0.lunchPauseEnabled = true
            $0.lunchStartMinutes = 12 * 60
            $0.lunchEndMinutes = 13 * 60 + 30
        }
        defer { harness.cleanup() }
        harness.start()
        let expected = try makeLocalDate(hour: 17, minute: 30)
        XCTAssertEqual(harness.engine.nextReminderAt, expected)
        harness.move(to: try makeLocalDate(hour: 12, minute: 0))
        harness.move(to: try makeLocalDate(hour: 13, minute: 30))
        harness.move(to: expected)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
    }

    func testSnoozeEligibilityMatchesActionAtLunchBoundary() throws {
        for (minute, expected) in [(44, true), (45, false), (47, false)] {
            let harness = makeHarness(date: try makeLocalDate(hour: 11, minute: 38)) {
                $0.lunchPauseEnabled = true
                $0.lunchStartMinutes = 12 * 60
                $0.lunchEndMinutes = 13 * 60 + 30
            }
            defer { harness.cleanup() }
            try harness.triggerReminder()
            harness.move(to: try makeLocalDate(hour: 11, minute: minute))
            XCTAssertEqual(harness.engine.canSnooze, expected)
            harness.engine.snooze()
            XCTAssertEqual(harness.engine.phase, expected ? .snoozed : .awaitingResponse)
        }
    }

    func testNoDeliveryChannelsCreateNoFalseOpportunityOrRetryStorm() throws {
        let harness = makeHarness { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = false
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()

        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
        XCTAssertEqual(harness.presenter.presentedCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.engine.phase, .overdue)
        for _ in 0..<20 { harness.advance(by: 1) }
        XCTAssertEqual(harness.notificationManager.deliveredCount, 0)
    }

    func testProactiveActivitySatisfiesDueRoundWhenNoDeliveryChannelExists() throws {
        let harness = makeHarness { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = false
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertNil(harness.engine.nextReminderAt)

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
        XCTAssertEqual(
            harness.engine.nextReminderAt,
            harness.clock.now.addingTimeInterval(5 * 60)
        )
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome
                .proactiveSatisfyingUpcomingReminder
                .celebrationText(language: .systemDefault)
        )
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
    }

    func testProactiveActivitySatisfiesDueRoundAfterNotificationDeliveryFailure() throws {
        let notifier = StubNotificationManager(results: [false])
        let harness = makeHarness(notificationManager: notifier) { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        XCTAssertEqual(harness.engine.phase, .overdue)
        XCTAssertNil(harness.engine.nextReminderAt)

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
        XCTAssertEqual(
            harness.engine.nextReminderAt,
            harness.clock.now.addingTimeInterval(5 * 60)
        )
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 0)
    }

    func testNotificationOnlySuccessCreatesOnePendingOpportunity() throws {
        let harness = makeHarness { settings in
            settings.popupEnabled = false
            settings.notificationsEnabled = true
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()

        XCTAssertEqual(harness.notificationManager.deliveredCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.presenter.presentedCount, 0)
    }

    func testLunchBreakDiscardsFortyNineMinutesAndRestartsFullThreshold() throws {
        let base = try makeLocalDate(hour: 11, minute: 10)
        let harness = makeHarness(date: base) { settings in
            settings.intervalMinutes = 50
            settings.workStartMinutes = 9 * 60
            settings.workEndMinutes = 18 * 60
            settings.lunchPauseEnabled = true
            settings.lunchStartMinutes = 12 * 60
            settings.lunchEndMinutes = 13 * 60 + 30
        }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 49 * 60)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 49 * 60)

        harness.move(to: try makeLocalDate(hour: 12, minute: 1))
        XCTAssertEqual(harness.engine.phase, .outsideSchedule)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)

        harness.move(to: try makeLocalDate(hour: 13, minute: 30))
        XCTAssertEqual(harness.engine.remainingInterval, 50 * 60)
    }

    func testPauseAndResumeRestartFullThresholdWithoutAddingCompletion() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 4 * 60)

        harness.engine.pause()
        XCTAssertEqual(harness.engine.phase, .paused)
        harness.advance(by: 60 * 60)
        harness.engine.resume()

        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.statsStore.today.eligibilitySnapshot, .scheduled)
    }

    func testCrossDayAndWeekendStartWithFreshThreshold() throws {
        let friday = try makeLocalDate(year: 2026, month: 7, day: 3, hour: 17, minute: 56)
        let harness = makeHarness(date: friday) { settings in
            settings.intervalMinutes = 5
            settings.workdaysOnly = true
            settings.workStartMinutes = 9 * 60
            settings.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 4 * 60)

        let monday = try makeLocalDate(year: 2026, month: 7, day: 6, hour: 9, minute: 0)
        harness.move(to: monday)

        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
    }

    func testShortLockFreezesCadenceClock() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 4 * 60)
        let lockedAt = harness.clock.now

        harness.engine.suspensionDidBegin(.sessionInactive, at: lockedAt)
        harness.clock.now = lockedAt.addingTimeInterval(5 * 60)
        harness.engine.tick()
        harness.engine.suspensionDidEnd(.sessionInactive, at: harness.clock.now)

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 4 * 60)
        XCTAssertEqual(harness.engine.remainingInterval, 60)
    }

    func testLongLockResetsCadenceWithoutClaimingActivity() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 4 * 60)
        let lockedAt = harness.clock.now

        harness.engine.suspensionDidBegin(.sessionInactive, at: lockedAt)
        harness.clock.now = lockedAt.addingTimeInterval(10 * 60)
        harness.engine.suspensionDidEnd(.sessionInactive, at: harness.clock.now)

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
    }

    func testShortSleepPausesGuideButShortLockLetsGuideContinue() {
        let sleepHarness = makeHarness()
        defer { sleepHarness.cleanup() }
        sleepHarness.start()
        sleepHarness.engine.startActivity()
        sleepHarness.advance(by: 20)
        XCTAssertEqual(sleepHarness.engine.accumulatedEligibleSeconds, 20)
        let sleptAt = sleepHarness.clock.now
        sleepHarness.engine.suspensionDidBegin(.sleep, at: sleptAt)
        sleepHarness.clock.now = sleptAt.addingTimeInterval(30)
        sleepHarness.engine.suspensionDidEnd(.sleep, at: sleepHarness.clock.now)
        XCTAssertEqual(sleepHarness.engine.guideElapsedSeconds, 20)
        XCTAssertEqual(sleepHarness.engine.accumulatedEligibleSeconds, 20)
        XCTAssertEqual(
            sleepHarness.presenter.guideDeadlines,
            [
                sleptAt.addingTimeInterval(40),
                sleepHarness.clock.now.addingTimeInterval(40)
            ]
        )

        let lockHarness = makeHarness()
        defer { lockHarness.cleanup() }
        lockHarness.start()
        lockHarness.engine.startActivity()
        lockHarness.advance(by: 20)
        XCTAssertEqual(lockHarness.engine.accumulatedEligibleSeconds, 20)
        let lockedAt = lockHarness.clock.now
        lockHarness.engine.suspensionDidBegin(.sessionInactive, at: lockedAt)
        lockHarness.clock.now = lockedAt.addingTimeInterval(30)
        lockHarness.engine.suspensionDidEnd(.sessionInactive, at: lockHarness.clock.now)
        XCTAssertEqual(lockHarness.engine.guideElapsedSeconds, 50)
        XCTAssertEqual(lockHarness.engine.accumulatedEligibleSeconds, 20)
        XCTAssertEqual(
            lockHarness.presenter.guideDeadlines,
            [lockedAt.addingTimeInterval(40)]
        )
    }

    func testOverlappingLocksSubtractSleepAndOnlyResumeOnceAllSourcesEnd() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.engine.startActivity()
        harness.advance(by: 20)
        let snapshotURL = harness.storageDirectory.appendingPathComponent(WidgetSnapshotStore.fileName)
        let originalSnapshot = try Data(contentsOf: snapshotURL)

        harness.engine.suspensionDidBegin(.screenLocked, at: harness.clock.now)
        harness.advance(by: 5)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.advance(by: 60)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.engine.suspensionDidBegin(.sessionInactive, at: harness.clock.now)
        harness.advance(by: 30)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        harness.engine.suspensionDidEnd(.screenLocked, at: harness.clock.now)
        harness.advance(by: 5)
        XCTAssertEqual(harness.engine.guideElapsedSeconds, 20)
        XCTAssertEqual(try Data(contentsOf: snapshotURL), originalSnapshot)

        harness.engine.suspensionDidEnd(.sessionInactive, at: harness.clock.now)
        XCTAssertEqual(harness.engine.guideElapsedSeconds, 30)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 20)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        let newDeadline = harness.clock.now.addingTimeInterval(30)
        XCTAssertEqual(harness.presenter.guideDeadlines.last, newDeadline)
        let snapshot = WidgetSnapshotStore.load(storageDirectory: harness.storageDirectory)
        XCTAssertEqual(snapshot.guideEndsAt, newDeadline)
        XCTAssertEqual(snapshot.progress(at: harness.clock.now), 0.5, accuracy: 0.001)
        harness.advance(by: 30)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 1)
    }

    func testOverlappingSuspensionsUseCombinedDurationForLongSuspensionReset() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.engine.startActivity()
        harness.advance(by: 15)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.advance(by: 240)
        harness.engine.suspensionDidBegin(.screenLocked, at: harness.clock.now)
        harness.advance(by: 120)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        harness.advance(by: 240)
        harness.engine.suspensionDidEnd(.screenLocked, at: harness.clock.now)
        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
    }

    func testShortLockPreservesRemainingWorkTimeForProactiveProtection() throws {
        let harness = makeHarness { $0.intervalMinutes = 20 }
        defer { harness.cleanup() }
        harness.start()
        let originalDeadline = try XCTUnwrap(harness.engine.nextReminderAt)
        harness.advance(by: 8 * 60)
        harness.engine.startActivity()
        harness.advance(by: 20)
        harness.engine.suspensionDidBegin(.screenLocked, at: harness.clock.now)
        harness.advance(by: 5 * 60)
        harness.engine.suspensionDidEnd(.screenLocked, at: harness.clock.now)
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.engine.nextReminderAt, originalDeadline.addingTimeInterval(5 * 60))
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 8 * 60 + 20)
    }

    func testOverlappingSuspensionsShiftResponseDeadlineOnlyOnce() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let deadline = try XCTUnwrap(harness.engine.activeReminderCycle?.responseDeadline)
        harness.engine.suspensionDidBegin(.screenLocked, at: harness.clock.now)
        harness.advance(by: 60)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.advance(by: 60)
        harness.engine.suspensionDidEnd(.screenLocked, at: harness.clock.now)
        XCTAssertEqual(harness.engine.activeReminderCycle?.responseDeadline, deadline)
        harness.advance(by: 60)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        XCTAssertEqual(harness.engine.activeReminderCycle?.responseDeadline, deadline.addingTimeInterval(180))
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testTimedPauseKeepsOriginalDeadlineDuringSleepAndExpiresWithoutAnotherDelay() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.engine.pause(minutes: 15)
        let deadline = harness.clock.now.addingTimeInterval(15 * 60)
        XCTAssertEqual(harness.engine.nextReminderAt, deadline)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.advance(by: 12 * 60)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        XCTAssertEqual(harness.engine.state, .paused(until: deadline))
        XCTAssertEqual(harness.engine.nextReminderAt, deadline)
        harness.engine.suspensionDidBegin(.screenLocked, at: harness.clock.now)
        harness.advance(by: 4 * 60)
        harness.engine.suspensionDidEnd(.screenLocked, at: harness.clock.now)
        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
    }

    func testPauseTodayPublishesMidnightDeadlineImmediately() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 14, minute: 30))
        defer { harness.cleanup() }
        harness.start()
        harness.engine.pauseToday()
        let deadline = try makeLocalDate(day: 2, hour: 0, minute: 0)
        XCTAssertEqual(harness.engine.nextReminderAt, deadline)
        XCTAssertEqual(WidgetSnapshotStore.load(storageDirectory: harness.storageDirectory).nextReminderAt, deadline)
    }

    func testShortSleepAcrossLunchStartDiscardsMorningWork() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 11, minute: 55)) {
            $0.lunchPauseEnabled = true
        }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 4 * 60)
        harness.engine.suspensionDidBegin(.sleep, at: harness.clock.now)
        harness.advance(by: 2 * 60)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)
        XCTAssertEqual(harness.engine.phase, .outsideSchedule)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
    }

    func testRestartAfterLongSuspensionExpiresPendingCycleAndResetsCadence() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let first = makeHarness(storageDirectory: directory, defaults: defaults)
        defer { first.cleanup() }
        try first.triggerReminder()
        first.engine.suspensionDidBegin(.screenLocked, at: first.clock.now)
        let restarted = makeHarness(
            storageDirectory: directory, defaults: defaults,
            date: first.clock.now.addingTimeInterval(ReminderTiming.longSuspensionThreshold)
        )
        restarted.start()
        XCTAssertNil(restarted.engine.activeReminderCycle)
        XCTAssertNil(restarted.statsStore.latestPendingCycle)
        XCTAssertEqual(restarted.engine.phase, .accumulating)
        XCTAssertEqual(restarted.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(restarted.statsStore.today.reminderOpportunityCount, 1)
    }

    func testRestartAfterShortSleepFreezesPendingOrSnoozedWindowExactlyOnce() throws {
        for snoozed in [false, true] {
            let defaults = makeDefaults()
            let directory = temporaryDirectory()
            let first = makeHarness(storageDirectory: directory, defaults: defaults)
            defer { first.cleanup() }
            try first.triggerReminder()
            if snoozed { first.engine.snooze() }
            let cycle = try XCTUnwrap(first.engine.activeReminderCycle)
            let deadline = try XCTUnwrap(first.engine.nextReminderAt)
            first.move(to: deadline.addingTimeInterval(-60))
            first.engine.suspensionDidBegin(.sleep, at: first.clock.now)

            let wake = first.clock.now.addingTimeInterval(120)
            for launch in [wake, wake.addingTimeInterval(2)] {
                let restarted = makeHarness(storageDirectory: directory, defaults: defaults, date: launch)
                restarted.start()
                XCTAssertEqual(restarted.engine.phase, snoozed ? .snoozed : .awaitingResponse)
                XCTAssertEqual(restarted.engine.activeReminderCycle?.id, cycle.id)
                XCTAssertEqual(restarted.engine.nextReminderAt, deadline.addingTimeInterval(120))
                XCTAssertEqual(restarted.statsStore.today.reminderOpportunityCount, 1)
            }
        }
    }

    func testLockBetweenTicksIncludesAwakeFractionBeforeFreeze() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.engine.startActivity()
        harness.advance(by: 20)
        harness.clock.now = harness.clock.now.addingTimeInterval(0.5)
        harness.engine.suspensionDidBegin(.screenLocked, at: harness.clock.now)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 20.5)
        harness.advance(by: 39.5)
        harness.engine.suspensionDidEnd(.screenLocked, at: harness.clock.now)
        XCTAssertEqual(harness.statsStore.today.completedCount, 1)
    }

    func testJumpOverLunchExpiresMorningReminderWithoutAfternoonCooldown() throws {
        let harness = makeHarness(date: try makeLocalDate(hour: 11, minute: 40)) {
            $0.lunchPauseEnabled = true
            $0.lunchStartMinutes = 720
            $0.lunchEndMinutes = 780
        }
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let id = try XCTUnwrap(harness.engine.activeReminderCycle?.id)
        harness.move(to: try makeLocalDate(hour: 13, minute: 1))
        XCTAssertEqual(harness.engine.phase, .accumulating)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.opportunityCooldownSeconds, 0)
        XCTAssertEqual(harness.notificationManager.cancelledCycleIDs, [id])
        XCTAssertNil(harness.statsStore.latestPendingCycle)
    }

    func testOrdinaryRelaunchAfterDeadlineRemovesExpiredNotification() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let first = makeHarness(storageDirectory: directory, defaults: defaults)
        defer { first.cleanup() }
        try first.triggerReminder()
        let id = try XCTUnwrap(first.engine.activeReminderCycle?.id)
        let restarted = makeHarness(
            storageDirectory: directory, defaults: defaults,
            date: first.clock.now.addingTimeInterval(ReminderTiming.responseWindow + 1)
        )
        restarted.start()
        XCTAssertNil(restarted.engine.activeReminderCycle)
        XCTAssertEqual(restarted.notificationManager.cancelledCycleIDs, [id])
    }

    func testLongSleepCancelsGuideAndDoesNotScore() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.engine.startActivity()
        harness.advance(by: 20)
        let sleptAt = harness.clock.now

        harness.engine.suspensionDidBegin(.sleep, at: sleptAt)
        harness.clock.now = sleptAt.addingTimeInterval(10 * 60)
        harness.engine.suspensionDidEnd(.sleep, at: harness.clock.now)

        XCTAssertNotEqual(harness.engine.phase, .guiding)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.engine.remainingInterval, 5 * 60)
    }

    func testProactiveGuideCrossingWorkScheduleEndUsesScheduleReset() throws {
        let base = try XCTUnwrap(
            Calendar.current.date(
                byAdding: .second,
                value: 30,
                to: makeLocalDate(hour: 17, minute: 59)
            )
        )
        let harness = makeHarness(date: base) { settings in
            settings.intervalMinutes = 45
            settings.workStartMinutes = 9 * 60
            settings.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.phase, .outsideSchedule)
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.proactiveFollowingSchedule.celebrationText(
                language: .systemDefault
            )
        )
        XCTAssertEqual(
            harness.presenter.completionMessages,
            [ActivityGuideCompletionOutcome.proactiveFollowingSchedule.celebrationText(
                language: .systemDefault
            )]
        )
    }

    func testProactiveGuideNearScheduleEndUsesActualReminderDateForProtection() throws {
        let base = try makeLocalDate(hour: 17, minute: 13)
        let harness = makeHarness(date: base) { settings in
            settings.intervalMinutes = 45
            settings.workStartMinutes = 9 * 60
            settings.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 40 * 60)
        let originalReminderAt = try XCTUnwrap(harness.engine.nextReminderAt)
        XCTAssertGreaterThan(
            originalReminderAt.timeIntervalSince(harness.clock.now),
            ReminderTiming.proactiveReminderProtectionWindow
        )

        harness.engine.startActivity()
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 41 * 60)
        XCTAssertEqual(harness.engine.nextReminderAt, originalReminderAt)
        XCTAssertEqual(
            harness.engine.celebrationText,
            ActivityGuideCompletionOutcome.proactivePreservingCadence.celebrationText(
                language: .systemDefault
            )
        )
    }

    func testScheduleSettingChangeDuringProactiveGuideCancelsGuideAndResetsCadence() {
        let harness = makeHarness { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 5 * 60)
        harness.engine.startActivity()
        harness.advance(by: 20)

        let dismissedBefore = harness.presenter.dismissedCount
        harness.settingsStore.update { $0.intervalMinutes = 60 }

        XCTAssertNotEqual(harness.engine.phase, .guiding)
        XCTAssertNil(harness.engine.currentReminderText)
        XCTAssertEqual(harness.presenter.dismissedCount, dismissedBefore + 1)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.remainingInterval, 60 * 60)
    }

    func testDateChangeDuringProactiveGuideCancelsGuideWithoutScoring() throws {
        let base = try XCTUnwrap(
            Calendar.current.date(
                byAdding: .second,
                value: 30,
                to: makeLocalDate(hour: 23, minute: 59)
            )
        )
        let harness = makeHarness(date: base) { $0.intervalMinutes = 45 }
        defer { harness.cleanup() }
        harness.start()
        harness.engine.startActivity()

        let dismissedBefore = harness.presenter.dismissedCount
        harness.advance(by: ReminderTiming.guidedActivityDuration)

        XCTAssertNotEqual(harness.engine.phase, .guiding)
        XCTAssertNil(harness.engine.currentReminderText)
        XCTAssertEqual(harness.presenter.dismissedCount, dismissedBefore + 1)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
    }

    func testOffHoursGuideCrossingMidnightClosesWithoutScoringAndCanRestart() throws {
        let start = try makeLocalDate(hour: 23, minute: 59).addingTimeInterval(30)
        let harness = makeHarness(date: start) {
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        harness.engine.recordManualActivity()
        let dismissedBefore = harness.presenter.dismissedCount
        harness.advance(by: 30)

        XCTAssertEqual(harness.engine.phase, .outsideSchedule)
        XCTAssertNil(harness.engine.currentReminderText)
        XCTAssertEqual(harness.presenter.dismissedCount, dismissedBefore + 1)
        XCTAssertEqual(harness.statsStore.today.dailyGoalActivityCount, 0)
        harness.engine.recordManualActivity()
        harness.advance(by: 60)
        XCTAssertEqual(harness.statsStore.today.qualifiedProactiveCount, 1)
    }

    func testCompletedFeedbackIsNotDismissedEarlyByMidnightOrScheduleChanges() throws {
        let start = try makeLocalDate(hour: 23, minute: 58).addingTimeInterval(59)
        let harness = makeHarness(date: start) {
            $0.workStartMinutes = 9 * 60
            $0.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        harness.engine.recordManualActivity()
        harness.advance(by: 60)
        XCTAssertEqual(harness.presenter.completionMessages.count, 1)
        let dismissedBefore = harness.presenter.dismissedCount

        harness.advance(by: 1)
        XCTAssertEqual(harness.presenter.dismissedCount, dismissedBefore)
        harness.settingsStore.update { $0.intervalMinutes = 60 }
        XCTAssertEqual(harness.presenter.dismissedCount, dismissedBefore)
    }

    func testRestartRestoresAccumulatorButDoesNotCountOfflineTime() {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = makeHarness(storageDirectory: directory, defaults: defaults, date: start)
        first.start()
        first.advance(by: 4 * 60)
        XCTAssertEqual(first.engine.accumulatedEligibleSeconds, 4 * 60)

        let restartDate = first.clock.now.addingTimeInterval(60 * 60)
        let restarted = makeHarness(storageDirectory: directory, defaults: defaults, date: restartDate)
        restarted.start()

        XCTAssertEqual(restarted.engine.accumulatedEligibleSeconds, 4 * 60)
        XCTAssertEqual(restarted.engine.remainingInterval, 60)
        restarted.cleanup()
    }

    func testRestartAfterLunchStartsFreshEvenIfMorningIntervalWasNearlyDue() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let configure: (inout AppSettings) -> Void = {
            $0.intervalMinutes = 50
            $0.lunchPauseEnabled = true
            $0.lunchStartMinutes = 12 * 60
            $0.lunchEndMinutes = 13 * 60 + 30
        }
        let first = makeHarness(
            storageDirectory: directory, defaults: defaults,
            date: try makeLocalDate(hour: 11, minute: 10), configure: configure
        )
        defer { first.cleanup() }
        first.start()
        first.advance(by: 49 * 60)
        XCTAssertEqual(first.engine.accumulatedEligibleSeconds, 49 * 60)

        let restarted = makeHarness(
            storageDirectory: directory, defaults: defaults,
            date: try makeLocalDate(hour: 13, minute: 30), configure: configure
        )
        restarted.start()
        XCTAssertEqual(restarted.engine.accumulatedEligibleSeconds, 0)
        restarted.advance(by: 60)
        XCTAssertEqual(restarted.engine.nextReminderAt, try makeLocalDate(hour: 14, minute: 20))
        XCTAssertEqual(restarted.presenter.presentedCount, 0)
    }

    func testRestartOnAnotherDayDiscardsExpiredOpportunityCooldown() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let first = makeHarness(
            storageDirectory: directory, defaults: defaults,
            date: try makeLocalDate(hour: 10, minute: 0)
        )
        defer { first.cleanup() }
        try first.triggerReminder()
        first.advance(by: ReminderTiming.responseWindow + 1)
        first.advance(by: 120)
        XCTAssertEqual(first.engine.opportunityCooldownSeconds, 180)

        let restarted = makeHarness(
            storageDirectory: directory, defaults: defaults,
            date: try makeLocalDate(day: 2, hour: 9, minute: 0)
        )
        restarted.start()
        XCTAssertEqual(restarted.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(restarted.engine.opportunityCooldownSeconds, 0)
        XCTAssertEqual(restarted.engine.remainingInterval, 5 * 60)
    }

    func testLegacyCheckpointOnlyRestoresProgressWithEvidenceOfContinuousSchedule() throws {
        let defaults = makeDefaults()
        let harness = makeHarness(defaults: defaults, date: try makeLocalDate(hour: 10, minute: 0))
        defer { harness.cleanup() }
        let store = ReminderSessionStateStore(defaults: defaults)
        store.saveCheckpoint(.init(accumulatedEligibleSeconds: 300, opportunityCooldownSeconds: 120))
        harness.start()
        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, 0)
        XCTAssertEqual(harness.engine.opportunityCooldownSeconds, 0)

        store.saveCheckpoint(.init(
            accumulatedEligibleSeconds: 300, opportunityCooldownSeconds: 0,
            automaticReminderWaitingSince: harness.clock.now.addingTimeInterval(-50)
        ))
        harness.start()
        XCTAssertEqual(harness.engine.phase, .waitingForIdle)
        harness.advance(by: 10)
        XCTAssertEqual(harness.engine.phase, .menuBarOnly)
    }

    func testRestartCancelsInProgressGuideWithoutScoring() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = makeHarness(storageDirectory: directory, defaults: defaults, date: start)
        try first.triggerReminder()
        first.engine.startActivity()
        first.advance(by: 20)

        let restarted = makeHarness(
            storageDirectory: directory,
            defaults: defaults,
            date: first.clock.now.addingTimeInterval(2)
        )
        restarted.start()

        XCTAssertNotEqual(restarted.engine.phase, .guiding)
        XCTAssertEqual(restarted.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(restarted.statsStore.today.reminderCompletedCount, 0)
        XCTAssertEqual(restarted.engine.accumulatedEligibleSeconds, 5 * 60)
        restarted.cleanup()
    }

    func testRestartDuringProactiveGuideRestoresAdvancedCadenceWithoutScoringOfflineTime() {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = makeHarness(
            storageDirectory: directory,
            defaults: defaults,
            date: start
        ) { $0.intervalMinutes = 45 }
        first.start()
        first.advance(by: 5 * 60)
        first.engine.startActivity()
        first.advance(by: 30)

        let restarted = makeHarness(
            storageDirectory: directory,
            defaults: defaults,
            date: first.clock.now.addingTimeInterval(2)
        ) { $0.intervalMinutes = 45 }
        restarted.start()

        XCTAssertNotEqual(restarted.engine.phase, .guiding)
        XCTAssertEqual(restarted.statsStore.today.dailyGoalActivityCount, 0)
        XCTAssertEqual(restarted.engine.accumulatedEligibleSeconds, 5 * 60 + 30)
        XCTAssertEqual(restarted.engine.remainingInterval, 39 * 60 + 30)
        restarted.cleanup()
    }

    func testLegacyPendingCycleGetsOnlyItsRemainingResponseWindow() throws {
        let defaults = makeDefaults()
        let directory = temporaryDirectory()
        let triggeredAt = Date(timeIntervalSince1970: 1_800_000_000)
        let first = makeHarness(storageDirectory: directory, defaults: defaults, date: triggeredAt)
        let cycleID = UUID()
        XCTAssertTrue(first.statsStore.beginReminderCycle(id: cycleID, at: triggeredAt))

        let restartedAt = triggeredAt.addingTimeInterval(5 * 60)
        let restarted = makeHarness(storageDirectory: directory, defaults: defaults, date: restartedAt)
        restarted.start()

        XCTAssertEqual(restarted.engine.activeReminderCycle?.id, cycleID)
        XCTAssertEqual(
            restarted.engine.activeReminderCycle?.responseDeadline,
            triggeredAt.addingTimeInterval(ReminderTiming.responseWindow)
        )
        restarted.cleanup()
    }

    func testDailyTargetUpdateChangesTodaySnapshotWithoutStoppingCadence() {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()

        harness.settingsStore.update { $0.dailyTarget = 12 }

        XCTAssertEqual(harness.statsStore.today.dailyTargetSnapshot, 12)
        XCTAssertEqual(harness.engine.phase, .accumulating)
    }

    func testLanguageChangeUpdatesCopyAndWidgetWithoutResettingCadence() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 2 * 60)
        let accumulated = harness.engine.accumulatedEligibleSeconds
        let nextReminderAt = try XCTUnwrap(harness.engine.nextReminderAt)
        let phase = harness.engine.phase
        let today = harness.statsStore.today

        harness.settingsStore.update { $0.language = .english }

        XCTAssertEqual(harness.engine.accumulatedEligibleSeconds, accumulated)
        XCTAssertEqual(harness.engine.nextReminderAt, nextReminderAt)
        XCTAssertEqual(harness.engine.phase, phase)
        XCTAssertEqual(harness.statsStore.today, today)
        XCTAssertEqual(harness.engine.statusText, "Reminders are active")
        XCTAssertEqual(harness.notificationManager.languages, [.english])
        XCTAssertEqual(harness.presenter.languages, [.english])
        XCTAssertEqual(
            WidgetSnapshotStore.load(
                storageDirectory: harness.storageDirectory
            ).language,
            .english
        )
    }

    func testLanguageChangeRelocalizesActiveReminderGuideAndCelebration() throws {
        let harness = makeHarness()
        defer { harness.cleanup() }
        try harness.triggerReminder()
        let activeCycle = try XCTUnwrap(harness.engine.activeReminderCycle)

        harness.settingsStore.update { $0.language = .english }

        XCTAssertEqual(harness.engine.phase, .awaitingResponse)
        XCTAssertEqual(harness.engine.activeReminderCycle?.id, activeCycle.id)
        XCTAssertTrue(harness.engine.currentReminderText?.hasPrefix("It is time") == true)

        harness.presenter.send(.completed)
        XCTAssertEqual(harness.engine.phase, .guiding)
        harness.settingsStore.update { $0.language = .simplifiedChinese }
        XCTAssertEqual(
            harness.engine.currentReminderText,
            ReminderMessages.guide(language: .simplifiedChinese)
        )

        harness.advance(by: ReminderTiming.guidedActivityDuration)
        XCTAssertNotNil(harness.engine.celebrationText)
        harness.settingsStore.update { $0.language = .english }
        XCTAssertTrue(harness.engine.celebrationText?.hasPrefix("Nice work") == true)
        XCTAssertEqual(harness.statsStore.today.reminderCompletedCount, 1)
        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 1)
    }

    func testNearEndOfScheduleDoesNotCreateOpportunityWithoutFullResponseWindow() throws {
        let base = try makeLocalDate(hour: 17, minute: 54)
        let harness = makeHarness(date: base) { settings in
            settings.intervalMinutes = 5
            settings.workStartMinutes = 9 * 60
            settings.workEndMinutes = 18 * 60
        }
        defer { harness.cleanup() }
        harness.start()
        harness.advance(by: 5 * 60)

        XCTAssertEqual(harness.statsStore.today.reminderOpportunityCount, 0)
        XCTAssertEqual(harness.presenter.presentedCount, 0)
    }

    func testDSTWorkBoundariesUseWallClockTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var settings = AppSettings()
        settings.workdaysOnly = false
        settings.workStartMinutes = 9 * 60
        settings.workEndMinutes = 18 * 60
        settings.lunchPauseEnabled = false

        for (month, day) in [(3, 8), (11, 1)] {
            let before = try XCTUnwrap(calendar.date(from: DateComponents(
                year: 2026, month: month, day: day, hour: 8, minute: 30
            )))
            let start = try XCTUnwrap(SchedulePolicy.nextAllowedDate(
                onOrAfter: before,
                settings: settings,
                calendar: calendar
            ))
            XCTAssertEqual(calendar.component(.hour, from: start), 9)
            XCTAssertEqual(calendar.component(.minute, from: start), 0)
        }
    }

    private func makeHarness(
        storageDirectory: URL? = nil,
        defaults: UserDefaults? = nil,
        date: Date = Date(timeIntervalSince1970: 1_800_000_000),
        notificationManager: StubNotificationManager? = nil,
        configure: (inout AppSettings) -> Void = { _ in }
    ) -> Harness {
        let directory = storageDirectory ?? temporaryDirectory()
        let defaults = defaults ?? makeDefaults()
        let clock = TestClock(now: date)
        let settingsStore = SettingsStore(defaults: defaults)
        settingsStore.update { settings in
            settings.workdaysOnly = false
            settings.workStartMinutes = 0
            settings.workEndMinutes = 24 * 60
            settings.lunchPauseEnabled = false
            settings.intervalMinutes = 5
            settings.popupEnabled = true
            settings.notificationsEnabled = false
            configure(&settings)
        }
        let statsStore = StatsStore(
            defaults: defaults,
            historyStorageDirectory: directory,
            date: date
        )
        let notifier = notificationManager ?? StubNotificationManager()
        let presenter = StubReminderPresenter()
        let sessionStore = ReminderSessionStateStore(defaults: defaults)
        let engine = ReminderEngine(
            settingsStore: settingsStore,
            statsStore: statsStore,
            notificationManager: notifier,
            reminderPresenter: presenter,
            widgetSyncController: WidgetSyncController(
                storageDirectory: directory,
                reloadTimelines: false
            ),
            sessionStateStore: sessionStore,
            nowProvider: { clock.now },
            inputIdleDuration: { clock.inputIdleDuration }
        )
        return Harness(
            storageDirectory: directory,
            clock: clock,
            settingsStore: settingsStore,
            statsStore: statsStore,
            engine: engine,
            notificationManager: notifier,
            presenter: presenter
        )
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SitRightReminderEngineTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "SitRightReminderEngineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeLocalDate(
        year: Int = 2026,
        month: Int = 7,
        day: Int = 1,
        hour: Int,
        minute: Int
    ) throws -> Date {
        try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )))
    }

    private final class TestClock {
        var now: Date
        var inputIdleDuration: TimeInterval? = 5
        init(now: Date) { self.now = now }
    }

    private final class StubNotificationManager: ReminderNotificationManaging {
        private(set) var deliveredCount = 0
        var canDeliverNotifications = true
        private(set) var permissionRefreshCount = 0

        func refreshAuthorizationStatus() { permissionRefreshCount += 1 }
        private(set) var cancelledCycleIDs: [UUID] = []
        private(set) var cancelledDeliveryKinds: [ReminderNotificationDelivery] = []
        private(set) var languages: [AppLanguage] = []
        var defersDelivery = false
        var defersEnqueue = false
        private var deferredEnqueues: [() -> Void] = []
        private var deferredDelivery: (id: UUID, completion: (ReminderNotificationSubmission) -> Void)?
        private var results: [Bool]
        private var actionHandler: ((ReminderNotificationAction) -> Void)?

        init(results: [Bool] = []) {
            self.results = results
        }

        func requestAuthorizationIfNeeded() {}

        func deliverReminder(
            cycleID: UUID,
            body: String,
            soundEnabled: Bool,
            allowsSnooze: Bool,
            delivery: ReminderNotificationDelivery,
            shouldEnqueue: @escaping () -> Bool,
            completion: @escaping (ReminderNotificationSubmission) -> Void
        ) {
            if defersEnqueue {
                deferredEnqueues.append { [weak self] in
                    self?.enqueue(cycleID: cycleID, shouldEnqueue: shouldEnqueue, completion: completion)
                }
                return
            }
            enqueue(cycleID: cycleID, shouldEnqueue: shouldEnqueue, completion: completion)
        }

        private func enqueue(
            cycleID: UUID,
            shouldEnqueue: () -> Bool,
            completion: @escaping (ReminderNotificationSubmission) -> Void
        ) {
            guard shouldEnqueue() else {
                completion(.deferred)
                return
            }
            deliveredCount += 1
            if defersDelivery {
                deferredDelivery = (cycleID, completion)
                return
            }
            completion(results.isEmpty || results.removeFirst() ? .delivered : .failed)
        }

        func finishDeferredEnqueue() {
            guard !deferredEnqueues.isEmpty else { return }
            deferredEnqueues.removeFirst()()
        }

        func finishDeferredDelivery() -> UUID? {
            guard let delivery = deferredDelivery else { return nil }
            deferredDelivery = nil
            delivery.completion(.delivered)
            return delivery.id
        }

        func cancelReminder(cycleID: UUID) {
            cancelledCycleIDs.append(cycleID)
        }

        func cancelReminder(cycleID: UUID, delivery: ReminderNotificationDelivery) {
            cancelledDeliveryKinds.append(delivery)
        }

        func setLanguage(_ language: AppLanguage) {
            languages.append(language)
        }

        func setReminderActionHandler(_ handler: @escaping (ReminderNotificationAction) -> Void) {
            actionHandler = handler
        }

        func send(_ action: ReminderNotificationAction) {
            actionHandler?(action)
        }
    }

    private final class StubReminderPresenter: ReminderPresenting {
        private(set) var presentedCount = 0
        private(set) var dismissedCount = 0
        private(set) var completionMessages: [String] = []
        private(set) var guideDeadlines: [Date] = []
        private(set) var languages: [AppLanguage] = []
        private var handler: ((ReminderAction) -> Void)?

        func present(message: String, completion: @escaping (ReminderAction) -> Void) {
            presentedCount += 1
            handler = completion
        }

        func presentGuide(endsAt: Date, completion: @escaping (ReminderAction) -> Void) {
            presentedCount += 1
            guideDeadlines.append(endsAt)
            handler = completion
        }

        func updateGuide(endsAt: Date) {
            guideDeadlines.append(endsAt)
        }

        func dismiss() {
            dismissedCount += 1
        }

        func presentGuideCompletion(message: String) {
            completionMessages.append(message)
        }

        func setLanguage(_ language: AppLanguage) {
            languages.append(language)
        }

        func send(_ action: ReminderAction) {
            handler?(action)
        }
    }

    @MainActor
    private struct Harness {
        let storageDirectory: URL
        let clock: TestClock
        let settingsStore: SettingsStore
        let statsStore: StatsStore
        let engine: ReminderEngine
        let notificationManager: StubNotificationManager
        let presenter: StubReminderPresenter

        func start() {
            engine.start(at: clock.now, schedulesTimer: false)
        }

        func advance(by interval: TimeInterval) {
            move(to: clock.now.addingTimeInterval(interval))
        }

        func move(to date: Date) {
            clock.now = date
            engine.tick()
        }

        func triggerReminder() throws {
            start()
            let due = try XCTUnwrap(engine.nextReminderAt)
            move(to: due)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: storageDirectory)
        }
    }
}
