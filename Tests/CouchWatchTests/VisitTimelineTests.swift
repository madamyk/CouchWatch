import XCTest
@testable import CouchWatch
@testable import CouchWatchApp

final class VisitTimelineTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func visit(_ start: Double, _ end: Double?, session: UUID = UUID()) -> Visit {
        Visit(id: UUID(), session: session, start: now.addingTimeInterval(start),
              lastSeen: now.addingTimeInterval(end ?? 0), end: end.map { now.addingTimeInterval($0) },
              reason: end == nil ? nil : .exit, photo: Data([1]))
    }

    func testSummaryCardsSkipUnusedAreasWithoutChangingSessionData() {
        let bed = WatchArea(name: "Bed", color: 0xFFA769, seat: WatchArea.couch.seat)
        let session = WatchSession(start: now.addingTimeInterval(-120), end: now, areas: [.couch, bed])
        let empty = SessionReview(session, visits: [], now: now)
        XCTAssertEqual(empty.visibleCategories.map(\.name), ["Not detected"])
        let review = SessionReview(session, visits: [visit(-90, -60, session: session.id)], now: now)
        XCTAssertEqual(review.visibleCategories.map(\.name), [WatchArea.couch.name, "Not detected"])
        XCTAssertEqual(review.visibleCategories.map(\.seconds), [30, 90])
        XCTAssertEqual(review.summaries.count, 2)
    }

    func testCompactTimeLabelsKeepSecondsForShortVisits() {
        XCTAssertEqual(elapsed(22), "22s")
        XCTAssertEqual(elapsed(60), "1m")
        XCTAssertEqual(elapsed(299), "4m 59s")
        XCTAssertEqual(elapsed(301), "5m")
        XCTAssertEqual(elapsed(3599), "1h")
        XCTAssertEqual(elapsed(3730), "1h 2m")
        XCTAssertEqual(now.rangeTime(duration: 299), now.preciseTime)
        XCTAssertEqual(now.rangeTime(duration: 300), now.warsaw)
    }

    func testSwitchPreservesReviewAndSidebarShortcutOpensLatest() {
        let older = UUID()
        var navigation = DashboardNavigation(page: .timeline, session: older, playhead: .event("old"))
        navigation.page = .camera
        navigation.page = .settings
        navigation.page = .timeline
        XCTAssertEqual(navigation.session, older)
        XCTAssertEqual(navigation.playhead, .event("old"))
        navigation.page = .camera
        navigation.reviewLatest(event: "recent")
        XCTAssertEqual(navigation.page, .timeline)
        XCTAssertNil(navigation.session)
        XCTAssertEqual(navigation.playhead, .event("recent"))
        navigation.reviewLatest()
        XCTAssertNil(navigation.playhead)
    }

    func testEndLabelsDistinguishLostFromConfirmedExit() {
        var item = visit(-60, -10)
        item.area.name = "Bed"
        item.reason = .lost
        XCTAssertEqual(SessionReview.Event(visit: item, ending: false).title, "Entered Bed")
        XCTAssertEqual(SessionReview.Event(visit: item, ending: true).title, "Bed · Last sighting")
        item.reason = .exit
        XCTAssertEqual(SessionReview.Event(visit: item, ending: true).title, "Left Bed")
    }

    func testDirectMovesShareOneChangeButKeepSeparateVisits() {
        let bed = WatchArea(name: "Bed", color: 0xFFA769, seat: WatchArea.couch.seat)
        let session = WatchSession(start: now.addingTimeInterval(-90), areas: [.couch, bed])
        let first = visit(-80, -60, session: session.id)
        var second = visit(-60, -20, session: session.id)
        second.area = bed
        let last = visit(-20, nil, session: session.id)
        let report = SessionReview(session, visits: [last, first, second], now: now)
        XCTAssertEqual(report.events.map(\.title), ["Entered Couch", "Moved from Couch to Bed", "Moved from Bed to Couch"])
        XCTAssertEqual(report.activity.map(\.interval.seconds), [20, 40, 20])
        XCTAssertEqual(report.activity.first?.outcome?.outcomeLabel, "Moved to Bed")
        XCTAssertTrue(report.activity.allSatisfy { $0.gapBefore == nil })
        XCTAssertEqual(report.activity.last?.entry.movedFrom, bed)
        XCTAssertEqual(report.activity[1].outcome?.id, report.activity.last?.entry.id)
        XCTAssertNil(report.activity.last?.outcome)
        let deleted = SessionReview(session, visits: [first, last], now: now)
        XCTAssertEqual(deleted.events.map(\.title), ["Entered Couch", "Left Couch", "Entered Couch"])
    }

    func testNoMoveAcrossGapSameAreaOrUnconfirmedEnd() {
        let bed = WatchArea(name: "Bed", color: 0xFFA769, seat: WatchArea.couch.seat)
        let session = WatchSession(start: now.addingTimeInterval(-90), areas: [.couch, bed])
        var first = visit(-80, -60, session: session.id)
        var next = visit(-60, nil, session: session.id)
        func titles() -> [String] {
            SessionReview(session, visits: [first, next], now: now).events.map(\.title)
        }
        XCTAssertEqual(titles(), ["Entered Couch", "Left Couch", "Entered Couch"])
        next.area = bed
        first.reason = .lost
        XCTAssertEqual(titles(), ["Entered Couch", "Couch · Last sighting", "Entered Bed"])
        first = visit(-80, -61, session: session.id)
        XCTAssertEqual(titles(), ["Entered Couch", "Left Couch", "Entered Bed"])
    }

    func testGapsDistinguishLastSightingFromConfirmedDeparture() {
        let bed = WatchArea(name: "Bed", color: 0xFFA769, seat: WatchArea.couch.seat)
        let session = WatchSession(start: now.addingTimeInterval(-240), areas: [.couch, bed])
        var first = visit(-220, -202, session: session.id)
        first.area = bed
        first.reason = .lost
        let couch = visit(-190, -162, session: session.id)
        var last = visit(-42, nil, session: session.id)
        last.area = bed
        let report = SessionReview(session, visits: [last, couch, first], now: now)
        XCTAssertEqual(report.activity.map(\.gapDuration), [nil, "12s", "2m"])
        XCTAssertEqual(report.events.map(\.title), ["Entered Bed", "Bed · Last sighting", "Entered Couch",
                                                   "Left Couch", "Entered Bed"])
        XCTAssertEqual(report.chart.total, 88)
        let afterDeletion = SessionReview(session, visits: [first, last], now: now)
        XCTAssertEqual(afterDeletion.activity.last?.gapBefore, 160)
        XCTAssertTrue(afterDeletion.activity.allSatisfy { $0.entry.movedFrom == nil })
    }

    func testAwayDurationKeepsBriefGapsAndRoundsSeconds() {
        let session = WatchSession(start: now.addingTimeInterval(-120), areas: [.couch])
        let visits = [visit(-110, -90, session: session.id), visit(-89.5, -70, session: session.id),
                      visit(-31.2, nil, session: session.id)]
        let report = SessionReview(session, visits: visits, now: now)
        XCTAssertEqual(report.activity.map(\.gapDuration), [nil, "<1s", "39s"])
    }

    func testRealGapsOrderAndOpenVisit() {
        let first = visit(-3600, -2700)
        let second = visit(-1800, nil)
        let chart = VisitTimeline(visits: [second, first], now: now)
        XCTAssertEqual(chart.intervals.map(\.id), [first.id, second.id])
        XCTAssertEqual(chart.intervals.map(\.offset), [0, 0.5])
        XCTAssertEqual(chart.intervals.map(\.width), [0.25, 0.5])
        XCTAssertEqual(chart.total, 2700)
        XCTAssertEqual(chart.longest, 1800)
        XCTAssertEqual(chart.tick(0.5), second.start)
        XCTAssertEqual(chart.sessions.map(\.id), [second.session, first.session])
        XCTAssertEqual(VisitTimeline(visits: [second], now: now.addingTimeInterval(10)).total, 1810)
    }

    func testScrubbingPreservesTimeAcrossGapsAndVisits() {
        let session = WatchSession(start: now.addingTimeInterval(-100), end: now, areas: [.couch])
        var first = visit(-90, -70, session: session.id)
        first.exitPhoto = Data([2])
        let second = visit(-30, -10, session: session.id)
        let report = SessionReview(session, visits: [first, second], now: now)
        for i in 0...100 {
            let time = report.chart.tick(Double(i) / 100)
            let cursor = report.cursor(for: .time(time))
            XCTAssertEqual(cursor.time, now.addingTimeInterval(Double(i) - 100))
            if !(10...30).contains(i) && !(70...90).contains(i) {
                XCTAssertNil(cursor.event)
            }
        }
        let gap = report.cursor(for: .time(report.chart.tick(0.55)))
        XCTAssertEqual(gap.previous?.date, first.end)
        XCTAssertEqual(gap.next?.date, second.start)
        XCTAssertEqual(report.event(at: report.chart.tick(0.26))?.photo, Data([2]))
        XCTAssertEqual(report.event(at: report.chart.tick(0.86))?.photo, second.photo)
        XCTAssertEqual(report.chart.tick(-0.2), session.start)
        XCTAssertEqual(report.chart.tick(1.5), now)
        XCTAssertEqual(report.cursor(for: .event(report.events[1].id)).time, first.end)
        let empty = SessionReview(session, visits: [], now: now).cursor(for: .time(report.chart.tick(0.2)))
        XCTAssertEqual(empty.time, now.addingTimeInterval(-80))
        XCTAssertNil(empty.event)
    }

    func testSessionAndShortVisit() {
        let earlier = visit(-500, -480)
        let latest = visit(-10, -5)
        let chart = VisitTimeline(visits: [earlier, latest], now: now, session: latest.session)
        XCTAssertEqual(chart.sessions.count, 2)
        XCTAssertEqual(chart.intervals.map(\.id), [latest.id])
        XCTAssertEqual(chart.total, 5)
        XCTAssertEqual(chart.end, latest.end)
        XCTAssertEqual(chart.end.timeIntervalSince(chart.start), 60)
        XCTAssertEqual(chart.intervals.first?.width, 5.0 / 60)
    }

    func testExpiryAndZeroDuration() {
        let expired = visit(-90000, -86400)
        let chart = VisitTimeline(visits: [expired], now: now)
        XCTAssertTrue(chart.intervals.isEmpty)
        XCTAssertTrue(chart.sessions.isEmpty)
        XCTAssertEqual(chart.longest, 0)
        let retained = visit(-90000, -86399)
        let point = visit(-1, -1)
        let visible = VisitTimeline(visits: [point, retained, expired], now: now)
        XCTAssertEqual(visible.intervals.map(\.id), [retained.id, point.id])
        XCTAssertEqual(visible.total, 3601)
        XCTAssertEqual(visible.intervals.last?.width, 0)
    }
}
