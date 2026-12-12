import Foundation

enum ReminderRunState: Equatable {
    case running
    case paused(until: Date?)
    case outsideHours
    case disabled
    case due
}

enum ReminderPhase: String, Codable, Equatable, Sendable {
    case accumulating
    case waitingForIdle
    case menuBarOnly
    case delivering
    case awaitingResponse
    case snoozed
    case guiding
    case overdue
    case paused
    case outsideSchedule
    case disabled
}

enum ReminderTiming {
    static let guidedActivityDuration: TimeInterval = 60
    static let completionFeedbackDuration: TimeInterval = 6
    static let responseWindow: TimeInterval = 10 * 60
    static let proactiveReminderProtectionWindow: TimeInterval = 10 * 60
    static let snoozeDuration: TimeInterval = 5 * 60
    static let longSuspensionThreshold: TimeInterval = 10 * 60
    static let minimumInputIdle: TimeInterval = 5
    static let maximumInputWait: TimeInterval = 60
}

private enum AutomaticReminderPresentation: Equatable {
    case waiting(since: Date)
    case menuBarOnly(since: Date)

    var menuBarOnlySince: Date? {
        guard case .menuBarOnly(let since) = self else { return nil }
        return since
    }
}

enum ActivityGuideCompletionOutcome: Equatable {
    case reminderResponse
    case proactivePreservingCadence
    case proactiveSatisfyingUpcomingReminder
    case proactiveFollowingSchedule

    func celebrationText(language: AppLanguage = .simplifiedChinese) -> String {
        switch self {
        case .reminderResponse:
            return language.text(
                "做得好，已完成 1 分钟活动。下一轮提醒已开始。",
                "Nice work. You completed a 1-minute break, and the next reminder cycle has started."
            )
        case .proactivePreservingCadence:
            return language.text(
                "做得好，已完成 1 分钟主动活动。原提醒时间不变。",
                "Nice work. You completed a proactive 1-minute break. Your original reminder time is unchanged."
            )
        case .proactiveSatisfyingUpcomingReminder:
            return language.text(
                "做得好，已完成 1 分钟主动活动。本轮提醒已满足。",
                "Nice work. You completed a proactive 1-minute break, so this reminder cycle is complete."
            )
        case .proactiveFollowingSchedule:
            return language.text(
                "做得好，已完成 1 分钟主动活动。提醒将按工作时段继续。",
                "Nice work. You completed a proactive 1-minute break. Reminders will continue during your work schedule."
            )
        }
    }

    var celebrationText: String { celebrationText() }

    func accessibilityAnnouncement(language: AppLanguage = .simplifiedChinese) -> String {
        celebrationText(language: language)
    }

    var accessibilityAnnouncement: String { accessibilityAnnouncement() }
}

@MainActor
protocol ReminderNotificationManaging: AnyObject {
    var canDeliverNotifications: Bool { get }
    func refreshAuthorizationStatus()
    func requestAuthorizationIfNeeded()
    func deliverReminder(
        cycleID: UUID, body: String, soundEnabled: Bool, allowsSnooze: Bool,
        delivery: ReminderNotificationDelivery,
        shouldEnqueue: @escaping () -> Bool,
        completion: @escaping (ReminderNotificationSubmission) -> Void
    )
    func cancelReminder(cycleID: UUID)
    func cancelReminder(cycleID: UUID, delivery: ReminderNotificationDelivery)
    func setLanguage(_ language: AppLanguage)
    func setReminderActionHandler(_ handler: @escaping (ReminderNotificationAction) -> Void)
}

extension NotificationManager: ReminderNotificationManaging {}

@MainActor
protocol ReminderPresenting: AnyObject {
    func present(message: String, completion: @escaping (ReminderAction) -> Void)
    func present(
        message: String, snoozeIsAvailable: @escaping (Date) -> Bool,
        completion: @escaping (ReminderAction) -> Void
    )
    func presentGuide(endsAt: Date, completion: @escaping (ReminderAction) -> Void)
    func updateGuide(endsAt: Date)
    func presentGuideCompletion(message: String)
    func presentGuideCompletion(
        outcome: ActivityGuideCompletionOutcome,
        language: AppLanguage
    )
    func setLanguage(_ language: AppLanguage)
    func dismiss()
}

extension ReminderPresenter: ReminderPresenting {}

extension ReminderPresenting {
    func present(
        message: String, snoozeIsAvailable: @escaping (Date) -> Bool,
        completion: @escaping (ReminderAction) -> Void
    ) {
        present(message: message, completion: completion)
    }

    func presentGuide(endsAt: Date, completion: @escaping (ReminderAction) -> Void) {
        present(message: ReminderMessages.guide(), completion: completion)
    }

    func updateGuide(endsAt: Date) {}

    func presentGuideCompletion(message: String) {}

    func presentGuideCompletion(
        outcome: ActivityGuideCompletionOutcome,
        language: AppLanguage
    ) {
        presentGuideCompletion(message: outcome.celebrationText(language: language))
    }

    func setLanguage(_ language: AppLanguage) {}
}

@MainActor
final class ReminderEngine: ObservableObject {
    @Published private(set) var now = Date()
    @Published private(set) var nextReminderAt: Date?
    @Published private(set) var state: ReminderRunState = .running
    @Published private(set) var currentReminderText: String?
    @Published private(set) var celebrationText: String?
    @Published private(set) var activeReminderCycle: ReminderCycleRecord?
    @Published private(set) var phase: ReminderPhase = .accumulating
    @Published private(set) var accumulatedEligibleSeconds: TimeInterval = 0
    @Published private(set) var opportunityCooldownSeconds: TimeInterval = 0
    @Published private(set) var guideElapsedSeconds: TimeInterval = 0

    private let settingsStore: SettingsStore
    private let statsStore: StatsStore
    private let notificationManager: ReminderNotificationManaging
    private let reminderPresenter: ReminderPresenting
    private let widgetSyncController: WidgetSyncController
    private let sessionStateStore: ReminderSessionStateStore
    private let nowProvider: () -> Date
    private let inputIdleDuration: () -> TimeInterval?

    private var timer: Timer?
    private var isPaused = false
    private var pauseUntil: Date?
    private var reminderShowing = false
    private var pendingDeliveryID: UUID?
    private var automaticReminderPresentation: AutomaticReminderPresentation?
    private var celebrationTask: Task<Void, Never>?
    private var celebrationOutcome: ActivityGuideCompletionOutcome?
    private var lastTickAt: Date?
    private var lastTickWasAllowed = false
    private var lastDateKey: String?
    private var deliveryBlocked = false
    private var retryNotificationAfter: Date?
    private var refreshNotificationPermissionAfter: Date?
    private let notificationRetryInterval: TimeInterval = 60
    private var guideActivityID: UUID?
    private var guideCycleID: UUID?
    private var guideStartedAt: Date?
    private var guideEndsAt: Date?
    private var suspensionStartedAt: Date?
    private var activeSuspensions: [SuspensionReason: Date] = [:]
    private var suspendedSleepDuration: TimeInterval = 0
    private var announcedGuideMilestones: Set<Int> = []
    private var lastPersistedCheckpoint: ReminderRuntimeCheckpoint?

    init(
        settingsStore: SettingsStore,
        statsStore: StatsStore,
        notificationManager: ReminderNotificationManaging,
        reminderPresenter: ReminderPresenting,
        widgetSyncController: WidgetSyncController,
        sessionStateStore: ReminderSessionStateStore,
        nowProvider: @escaping () -> Date = { Date() },
        inputIdleDuration: @escaping () -> TimeInterval?
    ) {
        self.settingsStore = settingsStore
        self.statsStore = statsStore
        self.notificationManager = notificationManager
        self.reminderPresenter = reminderPresenter
        self.widgetSyncController = widgetSyncController
        self.sessionStateStore = sessionStateStore
        self.nowProvider = nowProvider
        self.inputIdleDuration = inputIdleDuration

        self.settingsStore.onSettingsChanged = { [weak self] oldSettings, newSettings in
            self?.settingsDidChange(from: oldSettings, to: newSettings)
        }
        self.notificationManager.setReminderActionHandler { [weak self] action in
            self?.handleNotificationAction(action)
        }
    }

    func start(schedulesTimer: Bool = true) {
        start(at: nowProvider(), schedulesTimer: schedulesTimer)
    }

    func start(at startDate: Date, schedulesTimer: Bool = true) {
        now = startDate
        _ = statsStore.refreshForCurrentDay(at: startDate)
        lastDateKey = ActivityDay.makeDateKey(for: startDate)
        var checkpoint = sessionStateStore.loadCheckpoint()
        // Waiting timestamps also identify the work interval in older checkpoints.
        // Without any timestamp, elapsed work cannot safely be attributed to this interval.
        let origin = checkpoint.automaticReminderWaitingSince ?? checkpoint.menuBarOnlySince ?? checkpoint.sampledAt
        if origin.map({
            SchedulePolicy.isContinuouslyAllowed(from: $0, through: startDate, settings: settingsStore.settings)
        }) != true {
            checkpoint = .empty
        }
        accumulatedEligibleSeconds = checkpoint.accumulatedEligibleSeconds
        opportunityCooldownSeconds = checkpoint.opportunityCooldownSeconds
        automaticReminderPresentation = nil
        if let waitingSince = checkpoint.automaticReminderWaitingSince {
            automaticReminderPresentation = .waiting(since: waitingSince)
        } else if let menuBarOnlySince = checkpoint.menuBarOnlySince, opportunityCooldownSeconds > 0 {
            automaticReminderPresentation = .menuBarOnly(since: menuBarOnlySince)
        }
        var discardSuspendedCycle = false
        var shortSuspensionStart: Date?
        if let suspension = sessionStateStore.loadSuspension() {
            // A process can be terminated while the machine is asleep or the
            // session is locked, so the matching wake notification is not
            // guaranteed to arrive. Apply the same long-suspension boundary
            // during restoration before accepting another eligible second.
            let suspensionDuration = max(startDate.timeIntervalSince(suspension.startedAt), 0)
            if suspensionDuration >= ReminderTiming.longSuspensionThreshold {
                discardSuspendedCycle = true
                accumulatedEligibleSeconds = 0
                opportunityCooldownSeconds = 0
                automaticReminderPresentation = nil
            } else if suspensionDuration > 0 {
                shortSuspensionStart = suspension.startedAt
                if case .waiting(let start) = automaticReminderPresentation {
                    automaticReminderPresentation = .waiting(since: start.addingTimeInterval(suspensionDuration))
                }
            }
            sessionStateStore.clearSuspension()
        }
        // Force a write when restoration changed the cadence because of a
        // persisted long suspension.
        lastPersistedCheckpoint = nil
        lastTickAt = startDate
        lastTickWasAllowed = SchedulePolicy.isAllowed(startDate, settings: settingsStore.settings)

        if settingsStore.settings.notificationsEnabled {
            notificationManager.requestAuthorizationIfNeeded()
        }

        let remindersEnabled = settingsStore.settings.remindersEnabled
        if remindersEnabled {
            restorePauseState(at: startDate)
        } else {
            clearPauseState()
        }

        if remindersEnabled, !isPaused {
            if discardSuspendedCycle, let cycle = statsStore.latestPendingCycle {
                notificationManager.cancelReminder(cycleID: cycle.id)
            }
            let pendingCycleToRestore = discardSuspendedCycle ? nil : statsStore.latestPendingCycle
            _ = statsStore.settlePendingReminderCycles(
                except: pendingCycleToRestore?.id,
                outcome: .expired,
                at: startDate
            )
            if discardSuspendedCycle {
                activeReminderCycle = nil
            } else {
                restorePendingReminderCycle(at: startDate, suspendedSince: shortSuspensionStart)
            }
            refreshScheduleState(at: startDate)
        } else if remindersEnabled {
            automaticReminderPresentation = nil
            pendingDeliveryID = nil
            _ = statsStore.settlePendingReminderCycles(outcome: .skipped, at: startDate)
            activeReminderCycle = nil
            if reminderShowing {
                clearActiveReminder()
            }
        } else if !remindersEnabled {
            automaticReminderPresentation = nil
            pendingDeliveryID = nil
            _ = statsStore.settlePendingReminderCycles(outcome: .skipped, at: startDate)
            activeReminderCycle = nil
            if reminderShowing {
                clearActiveReminder()
            }
            nextReminderAt = nil
            state = .disabled
            phase = .disabled
        }
        updateTodaySnapshot(at: startDate)
        persistRuntimeCheckpoint()
        publishWidgetSnapshot()

        timer?.invalidate()
        guard schedulesTimer else { return }

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    func completeCurrentReminder() {
        startActivity()
    }

    func recordManualActivity() {
        startActivity()
    }

    func startActivity(cycleID requestedCycleID: UUID? = nil) {
        guard settingsStore.settings.remindersEnabled,
              suspensionStartedAt == nil,
              guideActivityID == nil else { return }

        let actionDate = nowProvider()
        if requestedCycleID == nil, canStartWaitingSnoozedBreak,
           let cycleID = activeReminderCycle?.id {
            guard SchedulePolicy.isAllowed(actionDate, settings: settingsStore.settings),
                  confirmSnoozedReminder(cycleID, at: actionDate) else { return }
            automaticReminderPresentation = nil
        }
        let cycle = activeReminderCycle
        if let requestedCycleID, cycle?.id != requestedCycleID { return }

        if let cycle {
            guard cycle.outcome == .pending,
                  cycle.snoozedUntil == nil,
                  cycle.responseDeadline.map({ actionDate <= $0 }) ?? false,
                  statsStore.startReminderGuide(id: cycle.id, at: actionDate) else {
                return
            }
            activeReminderCycle = statsStore.pendingCycle(id: cycle.id)
            guideCycleID = cycle.id
        } else {
            guard canRecordManualActivity else { return }
            guideCycleID = nil
        }

        pendingDeliveryID = nil
        guideActivityID = UUID()
        guideStartedAt = actionDate
        let endsAt = actionDate.addingTimeInterval(ReminderTiming.guidedActivityDuration)
        guideEndsAt = endsAt
        guideElapsedSeconds = 0
        announcedGuideMilestones.removeAll()
        phase = .guiding
        state = .due
        currentReminderText = ReminderMessages.guide(
            language: settingsStore.settings.language
        )
        if let cycleID = guideCycleID {
            notificationManager.cancelReminder(cycleID: cycleID)
        }
        // Starting the activity is an explicit user action, so the guide gets
        // its own visible countdown even when passive strong popups are off.
        reminderShowing = true
        reminderPresenter.presentGuide(
            endsAt: endsAt
        ) { [weak self] action in
            self?.handleReminderAction(action)
        }
        lastTickAt = actionDate
        ReminderAccessibility.announce(settingsStore.settings.language.text(
            "已开始 60 秒活动",
            "Started a 60-second break"
        ))
        publishWidgetSnapshot()
    }

    func snooze(minutes: Int = 5) {
        let actionDate = max(nowProvider(), now)
        guard let cycle = activeReminderCycle,
              let snoozedUntil = snoozeDate(at: actionDate, minutes: minutes) else { return }
        guard statsStore.snoozeReminderCycle(id: cycle.id, snoozedUntil: snoozedUntil) else { return }

        activeReminderCycle = statsStore.pendingCycle(id: cycle.id)
        guard activeReminderCycle?.snoozedUntil == snoozedUntil else { return }
        notificationManager.cancelReminder(cycleID: cycle.id)
        clearActiveReminder()
        nextReminderAt = snoozedUntil
        now = actionDate
        state = .running
        phase = .snoozed
        publishWidgetSnapshot()
    }

    func pause(minutes: Int? = nil) {
        guard settingsStore.settings.remindersEnabled else { return }

        let actionDate = nowProvider()
        cancelGuide()
        resolveActiveReminder(as: .skipped, at: actionDate)
        clearActiveReminder()

        now = actionDate
        resetCadence()
        let until = minutes.map { actionDate.addingTimeInterval(TimeInterval(max($0, 1)) * 60) }
        setPauseState(until.map(ReminderPauseState.until) ?? .indefinite)
        updateTodaySnapshot(at: actionDate, eligibility: .paused)
        publishWidgetSnapshot()
    }

    func pauseToday() {
        guard settingsStore.settings.remindersEnabled else { return }

        let actionDate = nowProvider()
        cancelGuide()
        resolveActiveReminder(as: .skipped, at: actionDate)
        clearActiveReminder()

        now = actionDate
        resetCadence()
        let tomorrow = Calendar.current.date(
            byAdding: .day,
            value: 1,
            to: Calendar.current.startOfDay(for: actionDate)
        )
        if let tomorrow {
            setPauseState(.until(tomorrow))
        } else {
            setPauseState(.indefinite)
        }
        updateTodaySnapshot(at: actionDate, eligibility: .paused)
        publishWidgetSnapshot()
    }

    func resume() {
        let actionDate = nowProvider()
        clearPauseState()
        resetCadence()
        lastTickAt = actionDate
        refreshScheduleState(at: actionDate)
        updateTodaySnapshot(at: actionDate)
        publishWidgetSnapshot()
    }

    func resetTimer() {
        let actionDate = nowProvider()
        cancelGuide()
        resolveActiveReminder(as: .skipped, at: actionDate)
        clearActiveReminder()
        clearPauseState()
        resetCadence()
        lastTickAt = actionDate
        refreshScheduleState(at: actionDate)
        publishWidgetSnapshot()
    }

    var remainingInterval: TimeInterval {
        switch phase {
        case .guiding:
            return max(ReminderTiming.guidedActivityDuration - guideElapsedSeconds, 0)
        case .awaitingResponse:
            return max(activeReminderCycle?.responseDeadline?.timeIntervalSince(now) ?? 0, 0)
        case .snoozed:
            return max(activeReminderCycle?.snoozedUntil?.timeIntervalSince(now) ?? 0, 0)
        case .overdue:
            return max(opportunityCooldownSeconds, 0)
        default:
            return max(reminderThreshold - accumulatedEligibleSeconds, 0)
        }
    }

    var canSnooze: Bool {
        snoozeDate(at: now, minutes: 5) != nil
    }

    private func snoozeDate(at date: Date, minutes: Int) -> Date? {
        guard phase == .awaitingResponse,
              let cycle = activeReminderCycle,
              cycle.outcome == .pending,
              cycle.snoozeCount == 0,
              let deadline = cycle.responseDeadline,
              date <= deadline else { return nil }
        let target = date.addingTimeInterval(
            minutes == 5 ? ReminderTiming.snoozeDuration : TimeInterval(max(minutes, 1)) * 60
        )
        guard SchedulePolicy.isContinuouslyAllowed(
            from: date,
            through: target.addingTimeInterval(ReminderTiming.responseWindow),
            settings: settingsStore.settings
        ) else { return nil }
        return target
    }

    var canCompleteReminder: Bool {
        phase == .awaitingResponse
            && activeReminderCycle?.outcome == .pending
            && activeReminderCycle?.snoozedUntil == nil
            && (activeReminderCycle?.responseDeadline.map { now <= $0 } ?? false)
    }

    var manualActivityAvailableAt: Date? {
        nil
    }

    var canStartWaitingSnoozedBreak: Bool {
        phase == .waitingForIdle && activeReminderCycle?.snoozedUntil != nil
    }

    var canRecordManualActivity: Bool {
        guard settingsStore.settings.remindersEnabled,
              !isPaused,
              guideActivityID == nil,
              activeReminderCycle == nil,
              statsStore.latestPendingCycle == nil,
              pendingDeliveryID == nil || phase == .waitingForIdle,
              [.accumulating, .overdue, .outsideSchedule, .waitingForIdle, .menuBarOnly].contains(phase) else {
            return false
        }
        return true
    }

    var appLanguage: AppLanguage {
        settingsStore.settings.language
    }

    var isProactiveGuide: Bool {
        phase == .guiding && guideActivityID != nil && guideCycleID == nil
    }

    var countdownText: String {
        let language = settingsStore.settings.language
        switch state {
        case .paused:
            return language.text("已暂停", "Paused")
        case .disabled:
            return language.text("已关闭", "Off")
        case .due:
            return phase == .guiding
                ? TimeFormatting.countdown(remainingInterval)
                : language.text("该活动了", "Time to move")
        case .outsideHours:
            return language.text("非工作时间", "Off hours")
        case .running:
            if phase == .snoozed {
                return language.text(
                    "已延后 \(TimeFormatting.countdown(remainingInterval))",
                    "Snoozed \(TimeFormatting.countdown(remainingInterval))"
                )
            }
            if phase == .overdue {
                return language.text("等待", "Waiting")
            }
            return TimeFormatting.countdown(remainingInterval)
        }
    }

    var menuBarTitle: String {
        let language = settingsStore.settings.language
        switch state {
        case .paused:
            return language.text("暂停", "Pause")
        case .disabled:
            return language.text("关闭", "Off")
        case .due:
            return phase == .guiding
                ? language.text("60秒", "60s")
                : language.text("活动", "Move")
        case .outsideHours:
            return language.text("休息", "Rest")
        case .running:
            return TimeFormatting.menuBarCountdown(remainingInterval)
        }
    }

    var statusText: String {
        let language = settingsStore.settings.language
        switch phase {
        case .waitingForIdle:
            return language.text("活动时间已到，等你停一下", "Break due. Waiting for a pause in input.")
        case .menuBarOnly:
            return language.text("本轮仅在菜单栏提示", "This break is shown in the menu bar only")
        case .delivering:
            return language.text("正在发送活动提醒", "Sending activity reminder")
        case .awaitingResponse:
            return language.text("等待开始 1 分钟活动", "Waiting to start a 1-minute break")
        case .snoozed:
            return language.text("已延后 5 分钟", "Reminder snoozed for 5 minutes")
        case .guiding:
            let remainingSeconds = Int(ceil(remainingInterval))
            let remainingText = language.quantity(
                remainingSeconds,
                simplifiedChineseUnit: "秒",
                englishSingular: "second",
                englishPlural: "seconds"
            )
            return language.text(
                "活动进行中，还剩 \(remainingText)",
                "Break in progress, \(remainingText) remaining"
            )
        case .overdue:
            return deliveryBlocked
                ? language.text(
                    "活动时间已到，提醒渠道不可用",
                    "It is time to move, but no reminder method is available"
                )
                : language.text("活动时间已到", "It is time to move")
        case .paused:
            guard let pauseUntil else { return language.text("已暂停", "Paused") }
            return language.text(
                "暂停到 \(language.formattedTime(pauseUntil))",
                "Paused until \(language.formattedTime(pauseUntil))"
            )
        case .outsideSchedule:
            return language.text("非提醒时段", "Outside reminder hours")
        case .disabled:
            return language.text("提醒已关闭", "Reminders are off")
        case .accumulating:
            break
        }

        switch state {
        case .running:
            return language.text("提醒进行中", "Reminders are active")
        case .paused(let until):
            guard let until else { return language.text("已暂停", "Paused") }
            return language.text(
                "暂停到 \(language.formattedTime(until))",
                "Paused until \(language.formattedTime(until))"
            )
        case .outsideHours:
            return language.text("非提醒时段", "Outside reminder hours")
        case .disabled:
            return language.text("提醒已关闭", "Reminders are off")
        case .due:
            return language.text("到活动时间了", "Time to move")
        }
    }

    var statusSystemImage: String {
        if [.guiding, .awaitingResponse, .waitingForIdle, .menuBarOnly].contains(phase) {
            return "figure.walk"
        }

        switch state {
        case .running:
            return "timer"
        case .paused:
            return "pause.circle"
        case .outsideHours:
            return "moon"
        case .disabled:
            return "power"
        case .due:
            return "arrow.triangle.2.circlepath"
        }
    }

    var progressFraction: Double {
        guard settingsStore.settings.intervalMinutes > 0 else {
            return 0
        }
        if phase == .guiding {
            return min(max(guideElapsedSeconds / ReminderTiming.guidedActivityDuration, 0), 1)
        }
        return min(max(accumulatedEligibleSeconds / reminderThreshold, 0), 1)
    }

    var nextReminderText: String {
        let language = settingsStore.settings.language
        guard let nextReminderAt else {
            return language.text("还没有安排下一次提醒", "No next reminder is scheduled")
        }
        return language.text(
            "下次 \(language.formattedTime(nextReminderAt))",
            "Next at \(language.formattedTime(nextReminderAt))"
        )
    }

    func tick() {
        tick(at: nowProvider())
    }

    func tick(at date: Date, enteringSuspension: Bool = false) {
        let previousState = state
        let previousPhase = phase
        let previousNextReminderAt = nextReminderAt
        let previousNow = now
        now = date
        let didChangeDay = statsStore.refreshForCurrentDay(at: date)
        defer {
            if didChangeDay || previousState != state || previousPhase != phase
                || previousNextReminderAt != nextReminderAt {
                publishWidgetSnapshot()
            }
        }

        // Sleep/lock notifications delimit a frozen interval. Timer callbacks
        // can still arrive while the session is inactive, so do not let those
        // callbacks advance either cadence clock (or the guide) a second time.
        if suspensionStartedAt != nil {
            lastTickAt = date
            return
        }

        let settings = settingsStore.settings
        guard settings.remindersEnabled else {
            state = .disabled
            phase = .disabled
            lastTickAt = date
            return
        }

        if isPaused {
            if let pauseUntil, now >= pauseUntil {
                clearPauseState()
                resetCadence()
                lastTickAt = date
                refreshScheduleState(at: date)
            } else {
                state = .paused(until: pauseUntil)
                phase = .paused
                lastTickAt = date
                return
            }
        }

        let dateKey = ActivityDay.makeDateKey(for: date)
        if lastDateKey != dateKey {
            resolveActiveReminder(as: .expired, at: date)
            cancelGuide()
            if reminderShowing {
                clearActiveReminder()
            }
            resetCadence()
            lastDateKey = dateKey
            lastTickAt = date
            lastTickWasAllowed = SchedulePolicy.isAllowed(
                date,
                settings: settings
            )
            phase = .accumulating
            state = .running
        }

        if phase == .guiding {
            let delta = max(date.timeIntervalSince(lastTickAt ?? previousNow), 0)
            advanceProactiveCadenceDuringGuide(to: date)
            guideElapsedSeconds = min(guideElapsedSeconds + delta, ReminderTiming.guidedActivityDuration)
            announceGuideMilestonesIfNeeded()
            lastTickAt = date
            if guideElapsedSeconds >= ReminderTiming.guidedActivityDuration {
                completeGuidedActivity(at: date)
            }
            persistRuntimeCheckpoint()
            return
        }

        let allowedNow = SchedulePolicy.isAllowed(date, settings: settings)
        let continuouslyAllowed = lastTickWasAllowed
            && SchedulePolicy.isContinuouslyAllowed(
                from: lastTickAt ?? date,
                through: date,
                settings: settings
            )

        guard allowedNow else {
            if lastTickWasAllowed || activeReminderCycle != nil {
                resolveActiveReminder(as: .expired, at: date)
                if reminderShowing { clearActiveReminder() }
                resetCadence()
            }
            lastTickWasAllowed = false
            lastTickAt = date
            state = .outsideHours
            phase = .outsideSchedule
            nextReminderAt = nextFreshReminderDate(after: date)
            updateTodaySnapshot(at: date)
            persistRuntimeCheckpoint()
            return
        }

        if !continuouslyAllowed, lastTickAt != nil {
            // A delayed timer can skip the entire lunch interval.
            resolveActiveReminder(as: .expired, at: date)
            if reminderShowing { clearActiveReminder() }
            resetCadence()
        }
        let elapsed = continuouslyAllowed ? max(date.timeIntervalSince(lastTickAt ?? date), 0) : 0
        lastTickAt = date
        lastTickWasAllowed = true

        let secondsUntilDue = max(remainingCadenceTime, opportunityCooldownSeconds)
        accumulatedEligibleSeconds = min(accumulatedEligibleSeconds + elapsed, reminderThreshold)
        if opportunityCooldownSeconds > 0 {
            opportunityCooldownSeconds = max(opportunityCooldownSeconds - elapsed, 0)
        }

        if enteringSuspension {
            // Account for the awake fraction since the last timer callback
            // without delivering a new reminder as the session locks.
            persistRuntimeCheckpoint()
            return
        }
        if pendingDeliveryID != nil, automaticWaitHasExpired(at: date) {
            expireOpportunity(at: date, menuBarOnly: true)
        } else if let cycle = activeReminderCycle {
            if let snoozedUntil = cycle.snoozedUntil {
                if date >= snoozedUntil {
                    redeliverSnoozedCycle(cycle, dueAt: snoozedUntil, at: date)
                } else {
                    phase = .snoozed
                    state = .running
                    nextReminderAt = snoozedUntil
                }
            } else if cycle.guideStartedAt == nil,
                      let responseDeadline = cycle.responseDeadline,
                      date > responseDeadline {
                expireOpportunity(at: date)
            } else {
                phase = .awaitingResponse
                state = .due
                nextReminderAt = cycle.responseDeadline
            }
        } else if pendingDeliveryID != nil {
            if automaticReminderPresentation == nil {
                phase = .delivering
            }
        } else if accumulatedEligibleSeconds >= reminderThreshold {
            if opportunityCooldownSeconds > 0 || !canAttemptDelivery(at: date) {
                phase = automaticReminderPresentation?.menuBarOnlySince != nil ? .menuBarOnly : .overdue
                state = .due
                nextReminderAt = opportunityCooldownSeconds > 0
                    ? forecastReminder(at: date, after: opportunityCooldownSeconds)
                    : nil
            } else if hasFullResponseWindow(startingAt: date) {
                let dueAt = max(
                    date.addingTimeInterval(-max(elapsed - secondsUntilDue, 0)),
                    retryNotificationAfter ?? .distantPast
                )
                if !hasAnyDeliveryChannel || canPresentAutomatically(dueAt: dueAt, at: date) {
                    fireReminder()
                }
            } else {
                automaticReminderPresentation = nil
                phase = .overdue
                state = .outsideHours
                nextReminderAt = nextFreshReminderDate(after: date)
            }
        } else {
            phase = .accumulating
            state = .running
            refreshNextReminderDate(at: date)
        }

        updateTodaySnapshot(at: date)
        persistRuntimeCheckpoint()
    }

    private var remainingCadenceTime: TimeInterval {
        max(reminderThreshold - accumulatedEligibleSeconds, 0)
    }

    private func canPresentAutomatically(dueAt: Date, at date: Date) -> Bool {
        let waitStartedAt: Date
        if case .waiting(let storedStart) = automaticReminderPresentation {
            waitStartedAt = storedStart
        } else {
            waitStartedAt = dueAt
        }

        automaticReminderPresentation = .waiting(since: waitStartedAt)
        if automaticWaitHasExpired(at: date) {
            expireOpportunity(at: date, menuBarOnly: true)
            return false
        }

        if hasStoppedInput {
            return true
        }

        showWaitingForIdle()
        return false
    }

    private var hasStoppedInput: Bool {
        (inputIdleDuration() ?? 0) >= ReminderTiming.minimumInputIdle
    }

    private func automaticWaitHasExpired(at date: Date) -> Bool {
        guard case .waiting(let start) = automaticReminderPresentation else { return false }
        return date.timeIntervalSince(start) >= ReminderTiming.maximumInputWait
    }

    private func showWaitingForIdle() {
        phase = .waitingForIdle
        state = .due
        nextReminderAt = nil
    }

    private func canEnqueueNotification(at date: Date) -> Bool {
        let settings = settingsStore.settings
        return settings.remindersEnabled && settings.notificationsEnabled
            && !isPaused && suspensionStartedAt == nil
            && !automaticWaitHasExpired(at: date)
            && hasFullResponseWindow(startingAt: date) && hasStoppedInput
    }

    private func beginNotificationSubmission(cycleID: UUID) -> Bool {
        let date = max(nowProvider(), now)
        guard pendingDeliveryID == cycleID,
              activeReminderCycle?.snoozedUntil.map({ $0 <= date }) ?? true,
              canEnqueueNotification(at: date) else { return false }
        automaticReminderPresentation = nil
        phase = .delivering
        return true
    }

    private func handleUnsubmittedNotification(
        _ submission: ReminderNotificationSubmission, at date: Date
    ) -> Bool {
        if suspensionStartedAt == nil, automaticWaitHasExpired(at: date) {
            expireOpportunity(at: date, menuBarOnly: true)
        } else if submission == .deferred {
            showWaitingForIdle()
        } else {
            automaticReminderPresentation = nil
            return false
        }
        publishWidgetSnapshot()
        return true
    }

    private func canAttemptDelivery(at date: Date) -> Bool {
        guard deliveryBlocked else { return true }
        let settings = settingsStore.settings
        if settings.popupEnabled { return true }
        guard settings.notificationsEnabled else { return false }

        if !notificationManager.canDeliverNotifications {
            if refreshNotificationPermissionAfter.map({ date >= $0 }) ?? true {
                refreshNotificationPermissionAfter = date.addingTimeInterval(notificationRetryInterval)
                notificationManager.refreshAuthorizationStatus()
            }
            return false
        }
        return retryNotificationAfter.map { date >= $0 } ?? true
    }

    private func canOfferNotificationSnooze(through deadline: Date) -> Bool {
        // The system UI cannot disable this action while the notification is visible.
        SchedulePolicy.isContinuouslyAllowed(
            from: deadline,
            through: deadline.addingTimeInterval(ReminderTiming.snoozeDuration + ReminderTiming.responseWindow),
            settings: settingsStore.settings
        )
    }

    private func fireReminder() {
        guard pendingDeliveryID == nil,
              activeReminderCycle == nil,
              hasAnyDeliveryChannel else {
            deliveryBlocked = true
            phase = .overdue
            state = .due
            nextReminderAt = nil
            return
        }

        deliveryBlocked = false
        retryNotificationAfter = nil
        refreshNotificationPermissionAfter = nil
        let actionDate = now
        let message = ReminderMessages.reminder(language: settingsStore.settings.language)
        let settings = settingsStore.settings
        let cycleID = UUID()
        let responseDeadline = actionDate.addingTimeInterval(ReminderTiming.responseWindow)
        if settings.popupEnabled {
            automaticReminderPresentation = nil
            guard establishReminderCycle(
                id: cycleID,
                at: actionDate,
                responseDeadline: responseDeadline
            ) else {
                phase = .overdue
                return
            }

            reminderShowing = true
            currentReminderText = message
            state = .due
            phase = .awaitingResponse
            nextReminderAt = responseDeadline
            if settings.notificationsEnabled {
                deliverAlongsidePopup(
                    cycleID: cycleID, message: message,
                    allowsSnooze: canOfferNotificationSnooze(through: responseDeadline),
                    delivery: .initial
                )
            }
            reminderPresenter.present(
                message: message,
                snoozeIsAvailable: { [weak self] date in self?.snoozeDate(at: date, minutes: 5) != nil }
            ) { [weak self] action in
                self?.handleReminderAction(action)
            }
            return
        }

        pendingDeliveryID = cycleID
        showWaitingForIdle()
        notificationManager.deliverReminder(
            cycleID: cycleID,
            body: message,
            soundEnabled: settings.soundEnabled,
            allowsSnooze: canOfferNotificationSnooze(through: responseDeadline),
            delivery: .initial,
            shouldEnqueue: { [weak self] in self?.beginNotificationSubmission(cycleID: cycleID) == true }
        ) { [weak self] submission in
            guard let self else { return }
            let delivered = submission == .delivered
            guard self.pendingDeliveryID == cycleID else {
                if delivered { self.notificationManager.cancelReminder(cycleID: cycleID) }
                return
            }
            self.pendingDeliveryID = nil
            let completionDate = max(self.nowProvider(), self.now)
            if self.handleUnsubmittedNotification(submission, at: completionDate) { return }
            let settings = self.settingsStore.settings
            guard !self.isPaused, self.suspensionStartedAt == nil,
                  settings.remindersEnabled, settings.notificationsEnabled,
                  SchedulePolicy.isContinuouslyAllowed(
                    from: actionDate,
                    through: completionDate.addingTimeInterval(ReminderTiming.responseWindow),
                    settings: settings
                  ) else {
                if delivered { self.notificationManager.cancelReminder(cycleID: cycleID) }
                self.refreshScheduleState(at: completionDate)
                self.publishWidgetSnapshot()
                return
            }

            let deadline = completionDate.addingTimeInterval(ReminderTiming.responseWindow)
            if delivered, self.establishReminderCycle(
                id: cycleID, at: completionDate, responseDeadline: deadline
            ) {
                self.phase = .awaitingResponse
                self.state = .due
                self.nextReminderAt = deadline
            } else {
                if delivered { self.notificationManager.cancelReminder(cycleID: cycleID) }
                self.deliveryBlocked = true
                self.retryNotificationAfter = self.notificationManager.canDeliverNotifications
                    ? completionDate.addingTimeInterval(self.notificationRetryInterval) : nil
                self.phase = .overdue
                self.state = .due
                self.nextReminderAt = nil
            }
            self.publishWidgetSnapshot()
        }
    }

    private func deliverAlongsidePopup(
        cycleID: UUID, message: String, allowsSnooze: Bool, delivery: ReminderNotificationDelivery
    ) {
        let expectedSnoozeCount = delivery == .initial ? 0 : 1
        notificationManager.deliverReminder(
            cycleID: cycleID,
            body: message,
            soundEnabled: settingsStore.settings.soundEnabled,
            allowsSnooze: allowsSnooze,
            delivery: delivery,
            shouldEnqueue: { [weak self] in
                guard let self, self.phase == .awaitingResponse,
                      let cycle = self.activeReminderCycle, cycle.id == cycleID,
                      cycle.snoozeCount == expectedSnoozeCount,
                      let deadline = cycle.responseDeadline else { return false }
                let date = max(self.nowProvider(), self.now)
                return date <= deadline && self.canEnqueueNotification(at: date)
            }
        ) { [weak self] submission in
            guard submission == .delivered, let self else { return }
            guard let cycle = self.activeReminderCycle,
                  cycle.id == cycleID, cycle.snoozeCount == expectedSnoozeCount,
                  cycle.snoozedUntil == nil, cycle.guideStartedAt == nil,
                  let deadline = cycle.responseDeadline, max(self.nowProvider(), self.now) <= deadline,
                  self.suspensionStartedAt == nil, self.settingsStore.settings.notificationsEnabled else {
                self.notificationManager.cancelReminder(cycleID: cycleID, delivery: delivery)
                return
            }
        }
    }

    private func handleReminderAction(_ action: ReminderAction) {
        switch action {
        case .completed:
            startActivity()
        case .snoozed:
            snooze()
        case .pausedToday:
            pauseToday()
        case .dismissed:
            if phase == .guiding {
                let actionDate = nowProvider()
                advanceProactiveCadenceDuringGuide(to: actionDate)
                endUncompletedGuide(at: actionDate, cancelled: true)
                publishWidgetSnapshot()
            } else {
                clearActiveReminder()
            }
        }
    }

    private func endUncompletedGuide(at date: Date, cancelled: Bool) {
        if let guideCycleID {
            if cancelled, activeReminderCycle?.id == guideCycleID {
                resolveActiveReminder(as: .skipped, at: date)
            } else {
                // The write failed or another process already owns the outcome.
                // Do not settle the same cycle again from stale in-memory state.
                activeReminderCycle = nil
            }
            if let start = guideStartedAt,
               SchedulePolicy.isContinuouslyAllowed(
                   from: start, through: date, settings: settingsStore.settings
               ) {
                accumulatedEligibleSeconds = reminderThreshold
                opportunityCooldownSeconds = reminderThreshold
                automaticReminderPresentation = nil
            } else {
                resetCadence()
            }
        }
        cancelGuide()
        clearActiveReminder()
        lastTickAt = date
        lastTickWasAllowed = SchedulePolicy.isAllowed(date, settings: settingsStore.settings)
        refreshScheduleState(at: date)
        persistRuntimeCheckpoint()
    }

    private func settingsDidChange(from oldSettings: AppSettings, to newSettings: AppSettings) {
        if newSettings.language != oldSettings.language {
            notificationManager.setLanguage(newSettings.language)
            reminderPresenter.setLanguage(newSettings.language)
            if phase == .guiding {
                currentReminderText = ReminderMessages.guide(language: newSettings.language)
            } else if currentReminderText != nil {
                currentReminderText = ReminderMessages.reminder(language: newSettings.language)
            }
            if let celebrationOutcome {
                celebrationText = celebrationOutcome.celebrationText(
                    language: newSettings.language
                )
            }
        }
        if newSettings.notificationsEnabled && !oldSettings.notificationsEnabled {
            notificationManager.requestAuthorizationIfNeeded()
        }
        if !newSettings.notificationsEnabled, oldSettings.notificationsEnabled,
           let cycleID = activeReminderCycle?.id {
            notificationManager.cancelReminder(cycleID: cycleID)
        }
        if newSettings.notificationsEnabled != oldSettings.notificationsEnabled
            || newSettings.popupEnabled != oldSettings.popupEnabled {
            deliveryBlocked = false
            retryNotificationAfter = nil
            refreshNotificationPermissionAfter = nil
        }

        if !newSettings.remindersEnabled {
            let actionDate = nowProvider()
            cancelGuide()
            resolveActiveReminder(as: .skipped, at: actionDate)
            _ = statsStore.settlePendingReminderCycles(outcome: .skipped, at: actionDate)
            clearActiveReminder()
            clearPauseState()
            nextReminderAt = nil
            state = .disabled
            phase = .disabled
            resetCadence()
            publishWidgetSnapshot()
            return
        }

        if !oldSettings.remindersEnabled {
            _ = statsStore.settlePendingReminderCycles(outcome: .skipped, at: nowProvider())
            activeReminderCycle = nil
        }

        if newSettings.hasReminderScheduleChange(comparedTo: oldSettings) {
            if isPaused {
                state = .paused(until: pauseUntil)
            } else {
                let actionDate = nowProvider()
                cancelGuide()
                resolveActiveReminder(as: .expired, at: actionDate)
                if reminderShowing {
                    clearActiveReminder()
                }
                resetCadence()
                lastTickAt = actionDate
                refreshScheduleState(at: actionDate)
            }
        }

        if newSettings.dailyTarget != oldSettings.dailyTarget {
            updateTodaySnapshot(at: nowProvider())
        }

        publishWidgetSnapshot()
    }

    private func scheduleNextReminder(from baseDate: Date) {
        resetCadence()
        lastTickAt = baseDate
        refreshScheduleState(at: baseDate)
    }

    private func showCelebration(for outcome: ActivityGuideCompletionOutcome) {
        celebrationTask?.cancel()
        celebrationOutcome = outcome
        celebrationText = outcome.celebrationText(language: settingsStore.settings.language)

        celebrationTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(ReminderTiming.completionFeedbackDuration))
            guard !Task.isCancelled else { return }
            celebrationOutcome = nil
            celebrationText = nil
        }
    }

    private func establishReminderCycle(id: UUID, at date: Date, responseDeadline: Date) -> Bool {
        guard statsStore.beginReminderCycle(
            id: id,
            at: date,
            responseDeadline: responseDeadline
        ) else { return false }
        activeReminderCycle = statsStore.pendingCycle(id: id)
        return activeReminderCycle != nil
    }

    private func restorePendingReminderCycle(at date: Date, suspendedSince: Date?) {
        guard let pendingCycle = statsStore.latestPendingCycle else {
            activeReminderCycle = nil
            return
        }

        // Cycles written by older builds had no persisted deadline. Reconstruct
        // the original ten-minute response window without granting a new one.
        var restoredCycle = pendingCycle
        if restoredCycle.responseDeadline == nil {
            let legacyDeadline = restoredCycle.lastPresentedAt.addingTimeInterval(ReminderTiming.responseWindow)
            _ = statsStore.markReminderCyclePresented(
                id: restoredCycle.id,
                at: restoredCycle.lastPresentedAt,
                responseDeadline: legacyDeadline
            )
            guard let updated = statsStore.pendingCycle(id: restoredCycle.id) else { return }
            restoredCycle = updated
        }

        let isCurrentDay = Calendar.current.isDate(restoredCycle.firstTriggeredAt, inSameDayAs: date)
        guard isCurrentDay,
              SchedulePolicy.isContinuouslyAllowed(
                from: restoredCycle.lastPresentedAt,
                through: date,
                settings: settingsStore.settings
              ) else {
            activeReminderCycle = restoredCycle
            resolveActiveReminder(as: .expired, at: date)
            return
        }

        if restoredCycle.guideStartedAt != nil {
            activeReminderCycle = restoredCycle
            resolveActiveReminder(as: .expired, at: date)
            accumulatedEligibleSeconds = reminderThreshold
            opportunityCooldownSeconds = reminderThreshold
            return
        }

        if let suspendedSince, restoredCycle.lastPresentedAt <= suspendedSince,
           let limit = restoredCycle.snoozedUntil?.addingTimeInterval(ReminderTiming.maximumInputWait)
                ?? restoredCycle.responseDeadline,
           suspendedSince <= limit,
           statsStore.shiftReminderCycleWindow(id: restoredCycle.id, by: date.timeIntervalSince(suspendedSince)) {
            guard let shifted = statsStore.pendingCycle(id: restoredCycle.id) else { return }
            restoredCycle = shifted
        }
        activeReminderCycle = restoredCycle
        if let snoozedUntil = restoredCycle.snoozedUntil, snoozedUntil > date {
            nextReminderAt = snoozedUntil
            phase = .snoozed
            return
        }

        if restoredCycle.snoozedUntil != nil {
            nextReminderAt = restoredCycle.snoozedUntil
            return
        }

        if let cycleDeadline = restoredCycle.responseDeadline,
           cycleDeadline >= date,
           Calendar.current.isDate(restoredCycle.firstTriggeredAt, inSameDayAs: date) {
            nextReminderAt = cycleDeadline
            phase = .awaitingResponse
        } else {
            resolveActiveReminder(as: .expired, at: date)
            accumulatedEligibleSeconds = reminderThreshold
            opportunityCooldownSeconds = reminderThreshold
        }
    }

    private func expireActiveReminderIfNeeded(at date: Date, settings: AppSettings) {
        guard let cycle = activeReminderCycle else { return }

        let isCurrentDay = Calendar.current.isDate(cycle.firstTriggeredAt, inSameDayAs: date)
        guard !isCurrentDay || !SchedulePolicy.isAllowed(date, settings: settings) else { return }

        resolveActiveReminder(as: .expired, at: date)
        clearActiveReminder()
    }

    private func resolveActiveReminder(as outcome: ReminderCycleOutcome, at date: Date) {
        pendingDeliveryID = nil
        guard let cycle = activeReminderCycle else { return }
        notificationManager.cancelReminder(cycleID: cycle.id)
        _ = statsStore.resolveReminderCycle(id: cycle.id, outcome: outcome, at: date)
        activeReminderCycle = nil
    }

    private func publishWidgetSnapshot() {
        widgetSyncController.publish(
            settings: settingsStore.settings,
            stats: statsStore.today,
            nextReminderAt: nextReminderAt,
            state: state,
            phase: phase,
            accumulatedEligibleSeconds: accumulatedEligibleSeconds,
            responseDeadline: activeReminderCycle?.responseDeadline,
            snoozedUntil: activeReminderCycle?.snoozedUntil,
            guideStartedAt: guideStartedAt,
            guideEndsAt: guideEndsAt,
            statusText: statusText,
            now: now
        )
    }

    private func clearActiveReminder() {
        reminderPresenter.dismiss()
        reminderShowing = false
        currentReminderText = nil
    }

    private func restorePauseState(at date: Date) {
        setPauseState(sessionStateStore.load(at: date), persist: false)
    }

    private func setPauseState(_ pauseState: ReminderPauseState, persist: Bool = true) {
        switch pauseState {
        case .none:
            isPaused = false
            pauseUntil = nil
        case .indefinite:
            isPaused = true
            pauseUntil = nil
            nextReminderAt = nil
            state = .paused(until: nil)
            phase = .paused
        case .until(let date):
            isPaused = true
            pauseUntil = date
            nextReminderAt = date
            state = .paused(until: date)
            phase = .paused
        }

        if persist {
            sessionStateStore.save(pauseState)
        }
    }

    private func clearPauseState() {
        setPauseState(.none)
    }

    private var reminderThreshold: TimeInterval {
        TimeInterval(max(settingsStore.settings.intervalMinutes, 1) * 60)
    }

    private var hasAnyDeliveryChannel: Bool {
        settingsStore.settings.popupEnabled || settingsStore.settings.notificationsEnabled
    }

    private func hasFullResponseWindow(startingAt date: Date) -> Bool {
        SchedulePolicy.isContinuouslyAllowed(
            from: date,
            through: date.addingTimeInterval(ReminderTiming.responseWindow),
            settings: settingsStore.settings
        )
    }

    private func handleNotificationAction(_ action: ReminderNotificationAction) {
        switch action {
        case .startActivity(let cycleID):
            startActivity(cycleID: cycleID)
        case .snooze(let cycleID):
            guard activeReminderCycle?.id == cycleID else { return }
            snooze()
        }
    }

    private func redeliverSnoozedCycle(_ cycle: ReminderCycleRecord, dueAt: Date, at date: Date) {
        guard pendingDeliveryID == nil else { return }
        guard cycle.snoozeCount == 1, hasAnyDeliveryChannel,
              hasFullResponseWindow(startingAt: date) else {
            expireOpportunity(at: date)
            return
        }
        guard canPresentAutomatically(dueAt: dueAt, at: date) else { return }
        let settings = settingsStore.settings
        let message = ReminderMessages.reminder(language: settingsStore.settings.language)
        if settings.popupEnabled {
            automaticReminderPresentation = nil
            guard confirmSnoozedReminder(cycle.id, at: date) else {
                expireOpportunity(at: date)
                return
            }
            reminderShowing = true
            currentReminderText = message
            if settings.notificationsEnabled {
                deliverAlongsidePopup(
                    cycleID: cycle.id, message: message, allowsSnooze: false, delivery: .afterSnooze
                )
            }
            reminderPresenter.present(
                message: message,
                snoozeIsAvailable: { _ in false }
            ) { [weak self] action in
                self?.handleReminderAction(action)
            }
            return
        }

        guard settings.notificationsEnabled else {
            expireOpportunity(at: date)
            return
        }
        pendingDeliveryID = cycle.id
        showWaitingForIdle()
        notificationManager.deliverReminder(
            cycleID: cycle.id,
            body: message,
            soundEnabled: settings.soundEnabled,
            allowsSnooze: false,
            delivery: .afterSnooze,
            shouldEnqueue: { [weak self] in self?.beginNotificationSubmission(cycleID: cycle.id) == true }
        ) { [weak self] submission in
            guard let self else { return }
            let delivered = submission == .delivered
            guard self.pendingDeliveryID == cycle.id else {
                if delivered {
                    self.notificationManager.cancelReminder(cycleID: cycle.id, delivery: .afterSnooze)
                }
                return
            }

            self.pendingDeliveryID = nil
            let completionDate = max(self.nowProvider(), self.now)
            if self.handleUnsubmittedNotification(submission, at: completionDate) { return }
            if self.suspensionStartedAt != nil
                || self.activeReminderCycle?.snoozedUntil.map({ $0 > completionDate }) == true {
                if delivered {
                    self.notificationManager.cancelReminder(cycleID: cycle.id, delivery: .afterSnooze)
                }
                self.phase = .snoozed
                self.state = .running
                self.nextReminderAt = self.activeReminderCycle?.snoozedUntil
                self.publishWidgetSnapshot()
                return
            }
            if !delivered || !self.settingsStore.settings.notificationsEnabled
                || !SchedulePolicy.isContinuouslyAllowed(
                    from: date,
                    through: completionDate.addingTimeInterval(ReminderTiming.responseWindow),
                    settings: self.settingsStore.settings
                )
                || !self.confirmSnoozedReminder(cycle.id, at: completionDate) {
                self.expireOpportunity(at: completionDate)
            }
            self.publishWidgetSnapshot()
        }
    }

    private func confirmSnoozedReminder(_ cycleID: UUID, at date: Date) -> Bool {
        let deadline = date.addingTimeInterval(ReminderTiming.responseWindow)
        guard statsStore.markReminderCyclePresented(
            id: cycleID, at: date, responseDeadline: deadline
        ) else { return false }
        activeReminderCycle = statsStore.pendingCycle(id: cycleID)
        guard activeReminderCycle?.responseDeadline == deadline else { return false }
        phase = .awaitingResponse
        state = .due
        nextReminderAt = deadline
        return true
    }

    private func expireOpportunity(at date: Date, menuBarOnly: Bool = false) {
        automaticReminderPresentation = menuBarOnly ? .menuBarOnly(since: date) : nil
        resolveActiveReminder(as: .expired, at: date)
        clearActiveReminder()
        accumulatedEligibleSeconds = reminderThreshold
        opportunityCooldownSeconds = reminderThreshold
        phase = menuBarOnly ? .menuBarOnly : .overdue
        state = .due
        nextReminderAt = forecastReminder(at: date, after: reminderThreshold)
        persistRuntimeCheckpoint()
    }

    private func advanceProactiveCadenceDuringGuide(to date: Date) {
        guard guideActivityID != nil, guideCycleID == nil else { return }

        let previousDate = lastTickAt ?? date
        let elapsed = max(date.timeIntervalSince(previousDate), 0)
        let settings = settingsStore.settings
        let allowedNow = SchedulePolicy.isAllowed(date, settings: settings)
        let continuouslyAllowed = lastTickWasAllowed
            && SchedulePolicy.isContinuouslyAllowed(
                from: previousDate,
                through: date,
                settings: settings
            )

        if continuouslyAllowed {
            accumulatedEligibleSeconds = min(
                accumulatedEligibleSeconds + elapsed,
                reminderThreshold
            )
            opportunityCooldownSeconds = max(
                opportunityCooldownSeconds - elapsed,
                0
            )
        } else if lastTickWasAllowed && elapsed > 0 {
            resetCadence()
        }

        lastTickWasAllowed = allowedNow
        lastTickAt = date
    }

    private func completeGuidedActivity(at date: Date) {
        let wasProactive = guideCycleID == nil
        guard let activityID = guideActivityID,
              let startedAt = guideStartedAt,
              activeReminderCycle?.id == guideCycleID,
              statsStore.completeGuidedActivity(
                activityID: activityID,
                startedCycle: activeReminderCycle,
                guideStartedAt: startedAt,
                completedAt: date
              ) else {
            endUncompletedGuide(at: date, cancelled: false)
            return
        }
        if let cycleID = guideCycleID {
            notificationManager.cancelReminder(cycleID: cycleID)
        }
        let isAllowedAtCompletion = SchedulePolicy.isAllowed(
            date,
            settings: settingsStore.settings
        )
        let secondsUntilUpcomingReminder: TimeInterval?
        if automaticReminderPresentation != nil {
            secondsUntilUpcomingReminder = 0
        } else if let nextReminderAt {
            secondsUntilUpcomingReminder = max(
                nextReminderAt.timeIntervalSince(date),
                0
            )
        } else if accumulatedEligibleSeconds >= reminderThreshold,
                  opportunityCooldownSeconds == 0 {
            // A blocked delivery channel can leave the cadence already due
            // without a concrete deadline. Completing an activity still
            // satisfies that due round instead of leaving the UI overdue.
            secondsUntilUpcomingReminder = 0
        } else {
            secondsUntilUpcomingReminder = nil
        }
        let proactiveActivitySatisfiesUpcomingReminder =
            wasProactive
            && isAllowedAtCompletion
            && secondsUntilUpcomingReminder.map {
                $0 <= ReminderTiming.proactiveReminderProtectionWindow
            } == true
        let completionOutcome: ActivityGuideCompletionOutcome
        if !wasProactive {
            completionOutcome = .reminderResponse
        } else if !isAllowedAtCompletion {
            completionOutcome = .proactiveFollowingSchedule
        } else if proactiveActivitySatisfiesUpcomingReminder {
            completionOutcome = .proactiveSatisfyingUpcomingReminder
        } else {
            completionOutcome = .proactivePreservingCadence
        }

        activeReminderCycle = nil
        cancelGuide()
        reminderShowing = false
        currentReminderText = nil
        if !wasProactive || proactiveActivitySatisfiesUpcomingReminder {
            resetCadence()
        }
        lastTickAt = date
        lastTickWasAllowed = SchedulePolicy.isAllowed(date, settings: settingsStore.settings)
        showCelebration(for: completionOutcome)
        let language = settingsStore.settings.language
        reminderPresenter.presentGuideCompletion(
            outcome: completionOutcome,
            language: language
        )
        ReminderAccessibility.announce(
            completionOutcome.accessibilityAnnouncement(language: language)
        )
        refreshScheduleState(at: date)
        updateTodaySnapshot(at: date)
        persistRuntimeCheckpoint()
    }

    private func cancelGuide() {
        guideActivityID = nil
        guideCycleID = nil
        guideStartedAt = nil
        guideEndsAt = nil
        guideElapsedSeconds = 0
        announcedGuideMilestones.removeAll()
    }

    private func resetCadence() {
        automaticReminderPresentation = nil
        accumulatedEligibleSeconds = 0
        opportunityCooldownSeconds = 0
        deliveryBlocked = false
        retryNotificationAfter = nil
        refreshNotificationPermissionAfter = nil
        nextReminderAt = nil
        lastPersistedCheckpoint = nil
        persistRuntimeCheckpoint()
    }

    private func refreshScheduleState(at date: Date) {
        now = date
        guard settingsStore.settings.remindersEnabled else {
            state = .disabled
            phase = .disabled
            nextReminderAt = nil
            return
        }
        guard !isPaused else {
            state = .paused(until: pauseUntil)
            phase = .paused
            return
        }
        guard SchedulePolicy.isAllowed(date, settings: settingsStore.settings) else {
            state = .outsideHours
            phase = .outsideSchedule
            nextReminderAt = nextFreshReminderDate(after: date)
            return
        }
        if let cycle = activeReminderCycle {
            if let snoozedUntil = cycle.snoozedUntil {
                state = .running
                phase = .snoozed
                nextReminderAt = snoozedUntil
            } else {
                state = .due
                phase = .awaitingResponse
                nextReminderAt = cycle.responseDeadline
            }
            return
        }
        if accumulatedEligibleSeconds >= reminderThreshold {
            state = .due
            if case .waiting = automaticReminderPresentation {
                phase = .waitingForIdle
                nextReminderAt = nil
                return
            }
            phase = automaticReminderPresentation?.menuBarOnlySince != nil ? .menuBarOnly : .overdue
            nextReminderAt = opportunityCooldownSeconds > 0
                ? forecastReminder(at: date, after: opportunityCooldownSeconds)
                : (deliveryBlocked ? nil : date)
            return
        }
        state = .running
        phase = .accumulating
        refreshNextReminderDate(at: date)
    }

    private func refreshNextReminderDate(at date: Date) {
        let candidate = date.addingTimeInterval(remainingCadenceTime)
        if SchedulePolicy.isContinuouslyAllowed(
            from: date,
            through: candidate.addingTimeInterval(ReminderTiming.responseWindow),
            settings: settingsStore.settings
        ) {
            nextReminderAt = candidate
        } else {
            nextReminderAt = nextFreshReminderDate(after: date)
            state = .outsideHours
        }
    }

    private func forecastReminder(at date: Date, after seconds: TimeInterval) -> Date? {
        let candidate = date.addingTimeInterval(seconds)
        if SchedulePolicy.isContinuouslyAllowed(
            from: date,
            through: candidate.addingTimeInterval(ReminderTiming.responseWindow),
            settings: settingsStore.settings
        ) {
            return candidate
        }
        return nextFreshReminderDate(after: date)
    }

    private func nextFreshReminderDate(after date: Date) -> Date? {
        let settings = settingsStore.settings
        var cursor = date
        for _ in 0..<42 {
            guard let nextAllowed = SchedulePolicy.nextAllowedDate(
                onOrAfter: cursor,
                settings: settings
            ), let intervalEnd = SchedulePolicy.allowedDateInterval(
                containing: nextAllowed,
                settings: settings,
                calendar: .current
            )?.end, intervalEnd > nextAllowed else { return nil }

            let candidate = nextAllowed.addingTimeInterval(reminderThreshold)
            if candidate.addingTimeInterval(ReminderTiming.responseWindow) < intervalEnd {
                return candidate
            }
            cursor = intervalEnd
        }
        return nil
    }

    private func persistRuntimeCheckpoint() {
        let waitingSince: Date?
        if case .waiting(let start) = automaticReminderPresentation {
            waitingSince = start
        } else {
            waitingSince = nil
        }
        let checkpoint = ReminderRuntimeCheckpoint(
            accumulatedEligibleSeconds: min(max(accumulatedEligibleSeconds, 0), reminderThreshold),
            opportunityCooldownSeconds: min(max(opportunityCooldownSeconds, 0), reminderThreshold),
            automaticReminderWaitingSince: waitingSince,
            menuBarOnlySince: automaticReminderPresentation?.menuBarOnlySince,
            sampledAt: now
        )
        if let previous = lastPersistedCheckpoint,
           previous.automaticReminderWaitingSince == checkpoint.automaticReminderWaitingSince,
           previous.menuBarOnlySince == checkpoint.menuBarOnlySince,
           abs(previous.accumulatedEligibleSeconds - checkpoint.accumulatedEligibleSeconds) < 15,
           abs(previous.opportunityCooldownSeconds - checkpoint.opportunityCooldownSeconds) < 15 {
            return
        }
        sessionStateStore.saveCheckpoint(checkpoint)
        lastPersistedCheckpoint = checkpoint
    }

    private func updateTodaySnapshot(
        at date: Date,
        eligibility override: ActivityDayEligibility? = nil
    ) {
        let eligibility: ActivityDayEligibility
        if let override {
            eligibility = override
        } else if settingsStore.settings.workdaysOnly && Calendar.current.isDateInWeekend(date) {
            eligibility = .nonWorkday
        } else if isPaused {
            eligibility = .paused
        } else {
            eligibility = .scheduled
        }
        _ = statsStore.updateDaySnapshot(
            at: date,
            dailyTarget: settingsStore.settings.dailyTarget,
            eligibility: eligibility
        )
    }

    private func announceGuideMilestonesIfNeeded() {
        if guideElapsedSeconds >= 30, announcedGuideMilestones.insert(30).inserted {
            ReminderAccessibility.announce(settingsStore.settings.language.text(
                "活动已进行 30 秒",
                "Break has been in progress for 30 seconds"
            ))
        }
        if guideElapsedSeconds >= 50, announcedGuideMilestones.insert(50).inserted {
            ReminderAccessibility.announce(settingsStore.settings.language.text(
                "还剩 10 秒",
                "10 seconds remaining"
            ))
        }
    }

    enum SuspensionReason {
        case sleep, sessionInactive, screenLocked
    }

    func suspensionDidBegin(_ reason: SuspensionReason, at date: Date = Date()) {
        guard activeSuspensions[reason] == nil else { return }
        activeSuspensions[reason] = date
        guard suspensionStartedAt == nil else { return }
        tick(at: date, enteringSuspension: true)
        suspensionStartedAt = date
        sessionStateStore.saveSuspension(startedAt: date, isSleep: reason == .sleep)
    }

    func suspensionDidEnd(_ reason: SuspensionReason, at date: Date = Date()) {
        guard let startedAt = activeSuspensions.removeValue(forKey: reason) else { return }
        if reason == .sleep {
            suspendedSleepDuration += max(date.timeIntervalSince(startedAt), 0)
        }
        // Wake and unlock are separate events. Only the last matching event
        // ends the frozen interval, even if the machine slept several times.
        guard activeSuspensions.isEmpty, let suspensionStartedAt else { return }
        let duration = max(date.timeIntervalSince(suspensionStartedAt), 0)
        let sleepDuration = min(suspendedSleepDuration, duration)
        self.suspensionStartedAt = nil
        suspendedSleepDuration = 0
        sessionStateStore.clearSuspension()

        if isPaused || !settingsStore.settings.remindersEnabled {
            // An explicit pause has its own wall-clock deadline.
            tick(at: date)
            return
        }

        if duration >= ReminderTiming.longSuspensionThreshold {
            resolveActiveReminder(as: .expired, at: date)
            cancelGuide()
            clearActiveReminder()
            resetCadence()
            phase = .accumulating
            state = .running
        } else {
            let continuous = SchedulePolicy.isContinuouslyAllowed(
                from: suspensionStartedAt, through: date, settings: settingsStore.settings
            )
            if !continuous {
                if phase != .guiding {
                    resolveActiveReminder(as: .expired, at: date)
                    if reminderShowing { clearActiveReminder() }
                }
                resetCadence()
            } else {
                if case .waiting(let start) = automaticReminderPresentation {
                    automaticReminderPresentation = .waiting(since: start.addingTimeInterval(duration))
                }
                // A started guide has already answered the reminder. Only its
                // own deadline moves; leave the response history untouched.
                if phase != .guiding, let cycle = activeReminderCycle,
                   statsStore.shiftReminderCycleWindow(id: cycle.id, by: duration) {
                    activeReminderCycle = statsStore.pendingCycle(id: cycle.id)
                }
            }
            if phase == .guiding {
                // A short lock may count toward a guide, but neither sleep nor
                // locked time advances the eligible-work cadence.
                guideElapsedSeconds = min(
                    guideElapsedSeconds + (duration - sleepDuration),
                    ReminderTiming.guidedActivityDuration
                )
                if isProactiveGuide {
                    nextReminderAt = forecastReminder(
                        at: date, after: max(remainingCadenceTime, opportunityCooldownSeconds)
                    )
                }
                if sleepDuration > 0, guideElapsedSeconds < ReminderTiming.guidedActivityDuration {
                    let endsAt = date.addingTimeInterval(remainingInterval)
                    guideEndsAt = endsAt
                    reminderPresenter.updateGuide(endsAt: endsAt)
                }
            }
        }
        lastTickAt = date
        lastTickWasAllowed = SchedulePolicy.isAllowed(date, settings: settingsStore.settings)
        tick(at: date)
        publishWidgetSnapshot()
    }
}

enum ReminderMessages {
    static func guide(language: AppLanguage = .simplifiedChinese) -> String {
        language.text(
            "按你的身体状况，换个姿势或活动 60 秒。",
            "Choose a comfortable movement or change position for 60 seconds."
        )
    }

    static func reminder(language: AppLanguage = .simplifiedChinese) -> String {
        language.text(
            "到活动时间了。按你的身体状况，换个姿势或活动 60 秒。",
            "It is time to move. Choose a comfortable movement or change position for 60 seconds."
        )
    }

    static func randomReminder() -> String {
        reminder()
    }
}

enum SchedulePolicy {
    static func isAllowed(_ date: Date, settings: AppSettings, calendar: Calendar = .current) -> Bool {
        if settings.workdaysOnly && calendar.isDateInWeekend(date) {
            return false
        }

        let minutes = minutesSinceMidnight(for: date, calendar: calendar)
        guard minutes >= settings.workStartMinutes, minutes < settings.workEndMinutes else {
            return false
        }

        if settings.lunchPauseEnabled,
           minutes >= settings.lunchStartMinutes,
           minutes < settings.lunchEndMinutes {
            return false
        }

        return true
    }

    static func shouldDisplayCountdown(
        at date: Date,
        nextReminderAt: Date?,
        settings: AppSettings,
        calendar: Calendar = .current
    ) -> Bool {
        guard isAllowed(date, settings: settings, calendar: calendar),
              let nextReminderAt else {
            return false
        }

        return calendar.isDate(date, inSameDayAs: nextReminderAt)
    }

    static func isContinuouslyAllowed(
        from startDate: Date,
        through endDate: Date,
        settings: AppSettings,
        calendar: Calendar = .current
    ) -> Bool {
        guard endDate >= startDate,
              isAllowed(startDate, settings: settings, calendar: calendar),
              isAllowed(endDate, settings: settings, calendar: calendar),
              let interval = allowedDateInterval(
                containing: startDate,
                settings: settings,
                calendar: calendar
              ) else {
            return false
        }

        return endDate < interval.end
    }

    static func nextReminderDate(
        from baseDate: Date,
        settings: AppSettings,
        calendar: Calendar = .current
    ) -> Date? {
        guard !allowedIntervals(settings: settings).isEmpty else {
            return nil
        }

        return dateByAddingAllowedTime(
            TimeInterval(max(settings.intervalMinutes, 1) * 60),
            to: baseDate,
            settings: settings,
            calendar: calendar
        )
    }

    static func nextAllowedDate(
        onOrAfter date: Date,
        settings: AppSettings,
        calendar: Calendar = .current
    ) -> Date? {
        for dayOffset in 0..<21 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: date)) else {
                continue
            }

            if settings.workdaysOnly && calendar.isDateInWeekend(day) {
                continue
            }

            for interval in allowedIntervals(settings: settings) {
                guard let start = wallClockDate(
                    minutesSinceMidnight: interval.start,
                    on: day,
                    calendar: calendar
                ), let end = wallClockDate(
                    minutesSinceMidnight: interval.end,
                    on: day,
                    calendar: calendar
                ) else {
                    continue
                }

                if dayOffset == 0 {
                    if date <= start { return start }
                    if date < end { return date }
                } else {
                    return start
                }
            }
        }

        return nil
    }

    private static func dateByAddingAllowedTime(
        _ duration: TimeInterval,
        to date: Date,
        settings: AppSettings,
        calendar: Calendar
    ) -> Date? {
        var remaining = max(duration, 0)
        let initialCursor: Date?
        if isAllowed(date, settings: settings, calendar: calendar) {
            initialCursor = date
        } else {
            initialCursor = nextAllowedDate(onOrAfter: date, settings: settings, calendar: calendar)
        }
        guard var cursor = initialCursor else { return nil }

        for _ in 0..<90 {
            guard let allowedInterval = allowedDateInterval(
                containing: cursor,
                settings: settings,
                calendar: calendar
            ) else {
                guard let nextStart = nextAllowedDate(
                    onOrAfter: cursor,
                    settings: settings,
                    calendar: calendar
                ), nextStart > cursor else {
                    return nil
                }
                cursor = nextStart
                continue
            }

            let available = allowedInterval.end.timeIntervalSince(cursor)
            if remaining < available {
                return cursor.addingTimeInterval(remaining)
            }

            remaining -= max(available, 0)
            guard let nextStart = nextAllowedDate(
                onOrAfter: allowedInterval.end,
                settings: settings,
                calendar: calendar
            ), nextStart > cursor else {
                return nil
            }

            if remaining <= 0 {
                return nextStart
            }

            cursor = nextStart
        }

        return cursor
    }

    private static func allowedIntervals(settings: AppSettings) -> [(start: Int, end: Int)] {
        guard settings.lunchPauseEnabled,
              settings.lunchStartMinutes < settings.lunchEndMinutes,
              settings.lunchStartMinutes < settings.workEndMinutes,
              settings.lunchEndMinutes > settings.workStartMinutes else {
            return [(settings.workStartMinutes, settings.workEndMinutes)]
        }

        let lunchStart = max(settings.lunchStartMinutes, settings.workStartMinutes)
        let lunchEnd = min(settings.lunchEndMinutes, settings.workEndMinutes)
        var intervals: [(start: Int, end: Int)] = []

        if settings.workStartMinutes < lunchStart {
            intervals.append((settings.workStartMinutes, lunchStart))
        }
        if lunchEnd < settings.workEndMinutes {
            intervals.append((lunchEnd, settings.workEndMinutes))
        }

        return intervals
    }

    fileprivate static func allowedDateInterval(
        containing date: Date,
        settings: AppSettings,
        calendar: Calendar
    ) -> DateInterval? {
        let day = calendar.startOfDay(for: date)
        if settings.workdaysOnly && calendar.isDateInWeekend(day) {
            return nil
        }

        for interval in allowedIntervals(settings: settings) {
            guard let start = wallClockDate(
                minutesSinceMidnight: interval.start,
                on: day,
                calendar: calendar
            ), let end = wallClockDate(
                minutesSinceMidnight: interval.end,
                on: day,
                calendar: calendar
            ),
                  date >= start,
                  date < end else {
                continue
            }

            return DateInterval(start: start, end: end)
        }

        return nil
    }

    private static func wallClockDate(
        minutesSinceMidnight: Int,
        on day: Date,
        calendar: Calendar
    ) -> Date? {
        let startOfDay = calendar.startOfDay(for: day)
        if minutesSinceMidnight == 24 * 60 {
            return calendar.date(byAdding: .day, value: 1, to: startOfDay)
        }

        guard (0..<(24 * 60)).contains(minutesSinceMidnight) else { return nil }
        return calendar.date(
            bySettingHour: minutesSinceMidnight / 60,
            minute: minutesSinceMidnight % 60,
            second: 0,
            of: startOfDay
        )
    }

    private static func minutesSinceMidnight(for date: Date, calendar: Calendar) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }
}
