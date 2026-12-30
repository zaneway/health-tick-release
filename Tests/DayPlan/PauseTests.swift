import XCTest
@testable import HealthTick

@MainActor
final class PauseTests: XCTestCase {
    private let start = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!

    private func makeState(_ db: Database, eyeCare: Bool = false) -> AppState {
        var config = AppConfig()
        config.workDays = Set(1...7)
        config.eyeCareMode = eyeCare
        if eyeCare { config.workMinutes = 20 }
        config.dayPlan.periods[0] = .init(blocks: [
            .init(round: 0, work: true, start: 9 * 3600, end: 10 * 3600)
        ])
        db.saveConfig(config)
        let state = AppState(db: db)
        state.startWork(at: start)
        return state
    }

    func testManualPauseClosesWorkImmediatelyAndResumeFollowsPlan() async {
        let db = Database(path: ":memory:")
        let state = makeState(db)
        state.remainingSeconds = 50 * 60
        state.togglePause(at: start.addingTimeInterval(600))
        XCTAssertEqual(db.todayWorkMinutes(), 10)
        XCTAssertEqual(state.todayWorkMinutes, 10)
        state.togglePause(at: start.addingTimeInterval(1200))
        XCTAssertEqual(state.remainingSeconds, 40 * 60)
        XCTAssertEqual(state.todayWorkMinutes, 10)
        state.remainingSeconds = 35 * 60
        state.refreshStats()
        XCTAssertEqual(state.todayWorkMinutes, 15)
        state.togglePause(at: start.addingTimeInterval(1500))
        XCTAssertEqual(db.recent7DaysWorkMinutes().last?.1, 15)
        XCTAssertEqual(db.last30DaysWorkMinutes().last?.1, 15)
        state.togglePause(at: start.addingTimeInterval(3700))
        XCTAssertTrue(state.isPlanGap)
        XCTAssertEqual(state.todayWorkMinutes, 15)
    }

    func testEyeCareResumesRemainingTimeWithoutCountingEarlierWorkTwice() async {
        let db = Database(path: ":memory:")
        let state = makeState(db, eyeCare: true)
        state.remainingSeconds = 10 * 60
        state.togglePause(at: start.addingTimeInterval(600))
        state.togglePause(at: start.addingTimeInterval(1200))
        XCTAssertEqual(state.remainingSeconds, 10 * 60)
        state.remainingSeconds = 5 * 60
        state.refreshStats()
        XCTAssertEqual(state.todayWorkMinutes, 15)
        state.togglePause(at: start.addingTimeInterval(1500))
        XCTAssertEqual(db.todayWorkMinutes(), 15)
    }

    func testShortWorkSegmentsAccumulateBeforeRounding() async {
        let db = Database(path: ":memory:")
        let state = makeState(db)
        state.remainingSeconds -= 30
        state.togglePause(at: start.addingTimeInterval(30))
        state.togglePause(at: start.addingTimeInterval(90))
        state.remainingSeconds -= 30
        state.refreshStats()
        XCTAssertEqual(state.todayWorkMinutes, 1)
        XCTAssertEqual(state.weekWorkData.last?.1, 1)
        state.togglePause(at: start.addingTimeInterval(120))
        XCTAssertEqual(db.todayWorkMinutes(), 1)
        XCTAssertEqual(db.recent7DaysWorkMinutes().last?.1, 1)
        XCTAssertEqual(db.last30DaysWorkMinutes().last?.1, 1)
    }

    func testResetWhilePausedPreservesWorkEndAndOffWorkDeadline() async {
        let db = Database(path: ":memory:")
        let state = makeState(db)
        var config = state.config
        config.workHoursEnabled = true
        config.offWorkSummaryEnabled = true
        var schedule = OffWorkSchedule(db: db, now: start)
        schedule.recordInput(at: start)
        state.remainingSeconds = 50 * 60
        state.togglePause(at: start.addingTimeInterval(600))
        state.reset()
        XCTAssertEqual(db.todayWorkMinutes(), 10)
        let reloaded = OffWorkSchedule(db: db, now: start.addingTimeInterval(1200))
        XCTAssertEqual(reloaded.nextReminder(config: config)?.deadline, start.addingTimeInterval(8 * 3600))
    }
}
