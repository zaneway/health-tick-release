import XCTest
@testable import HealthTick

@MainActor
final class TimerTransitionTests: XCTestCase {
    private let db = Database(path: ":memory:")
    private let start = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!

    private func time(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }

    // 09:00–10:00 work, 10:00–10:02 rest, then a gap until 10:15.
    private func makeState(_ configure: (inout AppConfig) -> Void = { _ in }) -> AppState {
        var config = AppConfig()
        config.workDays = Set(1...7)
        config.soundEnabled = false
        config.dayPlan.periods[0] = .init(blocks: [
            .init(round: 0, work: true, start: 32400, end: 36000),
            .init(round: 0, work: false, start: 36000, end: 36120),
            .init(round: 1, work: true, start: 36900, end: 40500),
        ])
        configure(&config)
        db.saveConfig(config)
        let state = AppState(db: db)
        state.startWork(at: start)
        return state
    }

    func testBreakCanFinishInGapWithoutMovingNextWorkBlock() async {
        let state = makeState()
        state.tick(at: time(3600))
        state.confirmBreak()
        state.tick(at: time(3720))
        XCTAssertEqual(state.phase, .breaking)
        XCTAssertEqual(db.todayCount(), 0)
        for _ in 0..<120 { state.overlayManager.monitorTick() }
        XCTAssertEqual(state.phase, .waiting)
        XCTAssertEqual(db.todayCount(), 1)
        state.confirmReturn(at: time(3730))
        XCTAssertTrue(state.isPlanGap)
        XCTAssertEqual(state.remainingSeconds, 770)
        state.tick(at: time(4500))
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(state.remainingSeconds, 3600)
    }

    func testPausedRestFreezesAndResumesExactlyOnce() async throws {
        let state = makeState()
        state.tick(at: time(3600))
        state.confirmBreak()
        state.overlayManager.monitorTick()
        state.togglePause(at: time(3601))
        state.overlayManager.monitorTick()
        XCTAssertEqual(state.remainingSeconds, 119)
        state.togglePause(at: time(3700))
        XCTAssertEqual(state.phase, .breaking)
        XCTAssertEqual(state.remainingSeconds, 119)
        for _ in 0..<120 { state.overlayManager.monitorTick() }
        XCTAssertEqual(db.todayCount(), 1)
        XCTAssertEqual(state.phase, .waiting)
        let sessions = try XCTUnwrap(db.exportAllData()["sessions"] as? [[String: Any]])
        XCTAssertEqual(sessions.first?["break_actual_seconds"] as? Int, 120)
    }

    func testPauseDuringSnoozeRetainsRemainingDelayThroughGap() async {
        let state = makeState()
        state.tick(at: time(3600))
        state.snoozeBreakFromAlert(minutes: 5, at: time(3600))
        state.tick(at: time(3660))
        state.togglePause(at: time(3660))
        state.togglePause(at: time(3720))
        XCTAssertTrue(state.snoozeActive)
        XCTAssertEqual(state.remainingSeconds, 240)
        state.tick(at: time(3959))
        XCTAssertEqual(state.remainingSeconds, 1)
        state.tick(at: time(3960))
        state.tick(at: time(3961))
        XCTAssertEqual(state.phase, .alerting)
        XCTAssertEqual(db.todaySkipCount(), 0)
    }

    func testSnoozeRequiresFreshAlertAndDoesNotBookWorkOrSkip() async {
        let state = makeState { $0.eyeCareMode = true }
        state.snoozeBreakFromAlert(minutes: 5, at: start)
        XCTAssertEqual(state.remainingSeconds, 3600)
        state.tick(at: time(3600))
        state.snoozeBreakFromAlert(minutes: 2, at: time(3600))
        state.snoozeBreakFromAlert(minutes: 5, at: time(3601))
        XCTAssertEqual(state.remainingSeconds, 120)
        state.tick(at: time(3720))
        XCTAssertFalse(state.snoozeActive)
        state.snoozeBreakFromAlert(minutes: 10, at: time(3720))
        XCTAssertEqual(state.remainingSeconds, 600)
        state.tick(at: time(4260))
        XCTAssertEqual(state.todayWorkMinutes, 60)
        XCTAssertEqual(db.todaySkipCount(), 0)
        state.tick(at: time(4320))
        state.skipBreakFromAlert()
        XCTAssertEqual(db.todaySkipCount(), 1)
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(db.loadTimerState().phase, "working")
    }

    func testLegacyEyeCareAlertCanStillBeSnoozedAndSkipped() async {
        var config = AppConfig()
        config.eyeCareMode = true
        config.workDays = Set(1...7)
        config.soundEnabled = false
        db.saveConfig(config)
        db.saveTimerState(phase: "alerting", targetTime: nil, pausedRemaining: 0)
        let state = AppState(db: db)
        state.restoreTimerState(at: start)
        XCTAssertEqual(state.phase, .alerting)
        state.snoozeBreakFromAlert(minutes: 2, at: start)
        state.tick(at: time(120))
        state.skipBreakFromAlert()
        XCTAssertEqual(db.todaySkipCount(), 1)
        XCTAssertEqual(db.todayWorkMinutes(), 0)
    }

    func testRestartResumesSnoozeAndOverdueReminderWithoutExtraWork() async {
        let state = makeState()
        state.tick(at: time(3600))
        state.snoozeBreakFromAlert(minutes: 5, at: time(3600))
        let resumed = AppState(db: db)
        resumed.restoreTimerState(at: time(3660))
        XCTAssertTrue(resumed.snoozeActive)
        XCTAssertEqual(resumed.remainingSeconds, 240)
        let overdue = AppState(db: db)
        overdue.restoreTimerState(at: time(3901))
        XCTAssertEqual(overdue.phase, .alerting)
        overdue.skipBreakFromAlert()
        XCTAssertEqual(db.todaySkipCount(), 1)
        XCTAssertEqual(db.todayWorkMinutes(), 60)
    }

    func testRestoredOrdinaryAlertStillExpiresAtPlanGap() async {
        let state = makeState()
        state.tick(at: time(3600))
        let restored = AppState(db: db)
        restored.restoreTimerState(at: time(3630))
        XCTAssertEqual(restored.phase, .alerting)
        let late = AppState(db: db)
        late.restoreTimerState(at: time(3730))
        XCTAssertTrue(late.isPlanGap)
        restored.tick(at: time(3720))
        XCTAssertTrue(restored.isPlanGap)
        XCTAssertEqual(db.todayCount(), 0)
    }

    func testPausedSnoozeRestoresCustomRestAndStaysOutOfExport() async throws {
        let state = makeState { $0.breakSeconds = 300 }
        state.tick(at: time(3600))
        state.snoozeBreakFromAlert(minutes: 5, at: time(3600))
        state.tick(at: time(3660))
        state.togglePause(at: time(3660))
        let config = try XCTUnwrap(db.exportAllData()["config"] as? [String: String])
        XCTAssertFalse(config.keys.contains { $0.hasPrefix("timer_") })
        let restored = AppState(db: db)
        restored.restoreTimerState(at: time(3750))
        XCTAssertEqual(restored.phase, .paused)
        restored.togglePause(at: time(3750))
        XCTAssertEqual(restored.remainingSeconds, 240)
        restored.tick(at: time(3990))
        restored.confirmBreak()
        XCTAssertEqual(restored.remainingSeconds, 120)
        XCTAssertEqual(db.todayWorkMinutes(), 60)
    }

    func testRelaunchDuringPausedBreakResumesRestInsteadOfStartingWork() async {
        let state = makeState()
        state.tick(at: time(3600))
        state.confirmBreak()
        state.overlayManager.monitorTick()
        state.togglePause(at: time(3601))
        let restored = AppState(db: db)
        restored.restoreTimerState(at: time(3750))
        XCTAssertEqual(restored.phase, .paused)
        restored.togglePause(at: time(3750))
        XCTAssertEqual(restored.phase, .breaking)
        XCTAssertEqual(restored.remainingSeconds, 119)
        restored.forceEndBreak()
        XCTAssertEqual(db.todaySkipCount(), 1)
    }

    func testScheduledQuietPeriodOverridesSnoozeAtDeadline() async {
        let state = makeState { $0.quietHours = [.init(start: "10:05", end: "10:15")] }
        state.tick(at: time(3600))
        state.snoozeBreakFromAlert(minutes: 5, at: time(3600))
        state.tick(at: time(3900))
        XCTAssertTrue(state.isInQuietHours)
        XCTAssertFalse(state.snoozeActive)
        XCTAssertEqual(state.phase, .paused)
        state.checkQuietHours(at: time(4500))
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(db.todayWorkMinutes(), 60)
    }

    func testManualResumeChecksQuietHoursBeforeNextPeriodicCheck() async {
        let state = makeState { config in
            config.eyeCareMode = true
            config.quietHours = [.init(start: "09:15", end: "09:30")]
        }
        state.togglePause(at: time(600))
        state.togglePause(at: time(900))
        XCTAssertTrue(state.isInQuietHours)
        XCTAssertEqual(state.phase, .paused)
        state.checkQuietHours(at: time(1800))
        XCTAssertEqual(state.phase, .paused)
    }

    func testQuietHoursSettleWorkAndRefreshBothChartsImmediately() async {
        let weekday = Calendar.current.component(.weekday, from: start)
        let state = makeState { $0.quietHours = [.init(start: "09:15", end: "09:30", weekdays: [weekday])] }
        state.refreshStats()
        state.tick(at: time(899))
        state.checkQuietHours(at: time(900))
        XCTAssertEqual(state.phase, .paused)
        XCTAssertEqual(db.todayWorkMinutes(), 15)
        XCTAssertEqual(state.todayWorkMinutes, 15)
        XCTAssertEqual(state.weekWorkData.last?.1, 15)
        XCTAssertEqual(state.last30DaysWorkMinutes().last?.1, 15)
    }

    func testEyeCareDoesNotSettleWorkBeforeDeadline() async {
        let state = makeState { $0.eyeCareMode = true }
        state.tick(at: time(3600).addingTimeInterval(-0.5))
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(state.remainingSeconds, 1)
        state.tick(at: time(3600))
        XCTAssertEqual(db.todayWorkMinutes(), 60)
        XCTAssertEqual(state.phase, .alerting)
    }

    func testQuietHoursStillApplyWhenSwitchingToEyeCare() async {
        let state = makeState { $0.workDays = [] }
        state.checkQuietHours(at: start)
        state.config.eyeCareMode = true
        state.config.workMinutes = 20
        state.config.breakConfirm = false
        state.restartCurrentPhase()
        XCTAssertTrue(state.isInQuietHours)
        XCTAssertEqual(state.phase, .paused)
        state.tick(at: Date().addingTimeInterval(1201))
        XCTAssertEqual(state.phase, .paused)
        state.activateOvertime()
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(state.remainingSeconds, 1200)
    }

    func testQuietHoursOnlyReleaseTheirOwnPause() async {
        // A weekday-specific quiet period suspends the timer without splitting the shared plan.
        let weekday = Calendar.current.component(.weekday, from: start)
        let state = makeState { $0.quietHours = [.init(start: "09:15", end: "09:30", weekdays: [weekday])] }
        XCTAssertEqual(state.phase, .working)
        state.togglePause(at: time(600))
        state.checkQuietHours(at: time(900))
        XCTAssertTrue(state.isInQuietHours)
        state.checkQuietHours(at: time(1800))
        XCTAssertFalse(state.isInQuietHours)
        XCTAssertEqual(state.phase, .paused)
        state.togglePause(at: time(1800))
        XCTAssertEqual(state.phase, .working)
    }

    func testQuietHoursBlockPendingAndStaleAlertActions() async {
        let state = makeState()
        state.tick(at: time(3600))
        XCTAssertEqual(state.phase, .alerting)
        state.config.workDays = []
        state.confirmBreak()
        XCTAssertTrue(state.isInQuietHours)
        XCTAssertEqual(state.phase, .paused)
        state.confirmBreak()
        XCTAssertEqual(state.phase, .paused)
        XCTAssertEqual(db.todayCount(), 0)
    }

    func testManualBreakChecksQuietHoursBeforeNextPoll() async {
        let state = makeState()
        state.config.workDays = []
        state.manualBreak()
        XCTAssertTrue(state.isInQuietHours)
        XCTAssertEqual(state.phase, .paused)
    }

    func testGoalStopSurvivesSameDayRestart() async {
        let state = makeState { $0.autoPauseOnGoal = true; $0.dailyGoal = 1 }
        state.tick(at: time(3600))
        state.markBreakCompleted()
        XCTAssertTrue(state.goalAutoStopped)
        let restored = AppState(db: db)
        restored.restoreTimerState(at: time(4500))
        XCTAssertTrue(restored.goalAutoStopped)
        XCTAssertEqual(restored.phase, .paused)
    }

    func testPreviewNeverReplacesActiveBreakOrStopsItsCountdown() async {
        let state = makeState()
        state.manualBreak()
        state.overlayManager.preview(position: .menuWindow)
        XCTAssertFalse(state.isPreview)
        state.overlayManager.monitorTick()
        XCTAssertEqual(state.remainingSeconds, 119)
    }

    func testPreviewDoesNotMutateWorkOrOverwriteRealAlert() async {
        let state = makeState()
        state.overlayManager.preview(position: .menuWindow)
        state.overlayManager.preview(position: .menuWindow)
        XCTAssertTrue(state.isPreview)
        XCTAssertEqual(state.phase, .working)
        XCTAssertEqual(state.remainingSeconds, 3600)
        state.tick(at: time(3600))
        XCTAssertFalse(state.isPreview)
        XCTAssertEqual(state.phase, .alerting)
    }

    func testWorkEndsBeforeConfirmationAndIsCountedOnceDuringSnooze() async {
        let state = makeState()
        state.tick(at: time(2400))
        XCTAssertEqual(state.last30DaysWorkMinutes().last?.1, 40)
        state.tick(at: time(3600))
        XCTAssertEqual(state.phase, .alerting)
        XCTAssertEqual(db.todayWorkMinutes(), 60)
        XCTAssertEqual(state.todayWorkMinutes, 60)
        state.showOffWorkSummary(for: start)
        XCTAssertEqual(state.offWorkSummary?.workMinutes, 60)
        state.dismissOffWorkSummary()
        state.snoozeBreakFromAlert(minutes: 5, at: time(3600))
        state.refreshStats()
        XCTAssertEqual(state.todayWorkMinutes, 60)
        XCTAssertEqual(state.weekWorkData.last?.1, 60)
    }
}
