import XCTest
import SQLite3
@testable import CouchWatch
@testable import CouchWatchApp

final class SessionManagementTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func t(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    private func visit(_ session: UUID) -> Visit {
        Visit(id: UUID(), session: session, start: t(10), lastSeen: t(18), end: t(20),
              reason: .exit, photo: Data([1]), exitPhoto: Data([2]))
    }

    func testRecoveryUsesLatestDurableEventEvenBetweenHeartbeats() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let bark = WatchSession(start: start, areas: [.couch])
        let talk = WatchSession(start: start, areas: [.couch])
        let photo = WatchSession(start: start, areas: [.couch])
        let heartbeat = WatchSession(start: start, areas: [.couch])
        do {
            let db = try History(path: file.path, now: start)
            for watch in [bark, talk, photo, heartbeat] { try db.begin(watch) }
            try db.recordSound(.init(kind: .bark, time: t(5)), session: bark.id)
            try db.recordSound(.init(kind: .talk, time: t(15)), session: talk.id)
            try db.recordSound(.init(kind: .bark, time: t(5)), session: photo.id)
            XCTAssertNotNil(try db.saveBarkPhoto(session: photo.id, episode: t(5), captured: t(6), jpeg: Data([1])))
            try db.record([], session: heartbeat.id, at: t(20))
            try db.record([], session: heartbeat.id, at: t(10))
        }
        let recovered = try History(path: file.path, now: t(30))
        let watches = try recovered.sessions()
        for (watch, end) in [(bark, 5.0), (talk, 15), (photo, 6), (heartbeat, 20)] {
            XCTAssertEqual(watches.first { $0.id == watch.id }?.end, t(end))
        }
        try recovered.purge(now: t(86400 + 4))
        XCTAssertEqual(try recovered.sessions().first { $0.id == bark.id }?.sounds.count, 1)
        try recovered.purge(now: t(86400 + 5))
        XCTAssertFalse(try recovered.sessions().contains { $0.id == bark.id })
    }

    func testEndingSessionClosesAnyUnreportedOpenVisit() throws {
        let db = try History(path: ":memory:", now: start)
        let watch = WatchSession(start: start, areas: [.couch])
        let open = Visit(id: UUID(), session: watch.id, start: t(1), lastSeen: t(10), photo: Data([1]))
        try db.begin(watch)
        try db.record([open], session: watch.id, at: t(10))
        try db.record([], session: watch.id, at: t(15), ending: true)
        let closed = try XCTUnwrap(db.visits(now: t(20)).first)
        XCTAssertEqual(closed.end, t(10))
        XCTAssertEqual(closed.reason, .interrupted)
        try db.updateSession(watch.id, action: .delete, now: t(20))
        XCTAssertNil(try db.dashboardPhoto(open.id, now: t(20)))
    }

    func testSecondOpenCannotInterruptLiveSession() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let watch = WatchSession(start: start, areas: [.couch])
        do {
            let first = try History(path: file.path, now: start)
            try first.begin(watch)
            XCTAssertThrowsError(try History(path: file.path, now: t(1))) {
                XCTAssertTrue($0.localizedDescription.contains("in use"))
            }
            try first.recordSound(.init(kind: .bark, time: t(5)), session: watch.id)
            try first.record([], session: watch.id, at: t(10), ending: true)
            XCTAssertThrowsError(try first.record([visit(watch.id)], session: watch.id, at: t(20)))
            XCTAssertThrowsError(try first.recordSound(.init(kind: .howl, time: t(20)), session: watch.id))
        }
        let reopened = try History(path: file.path, now: t(30))
        XCTAssertTrue(try reopened.visits(now: t(30)).isEmpty)
        let saved = try XCTUnwrap(reopened.sessions().first)
        XCTAssertEqual(saved.end, t(10))
        XCTAssertEqual(saved.sounds.map(\.kind), [.bark])
    }

    @MainActor func testUnavailableHistoryBlocksCameraEvenWithoutTrackingAndCanRetry() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "trackCouchVisits")
        defaults.set(true, forKey: "detectBarks")
        let camera = SimulatedCamera(), source = SimulatedSounds()
        var available = false, prompts = 0
        let monitor = Monitor(defaults: defaults, camera: camera, requestMicrophone: { prompts += 1; return true },
            loadHistory: {
                guard available else { throw CocoaError(.fileReadNoPermission) }
                return try History(path: ":memory:")
            }, makeDogSoundSource: { source })
        defer { monitor.stop() }
        await monitor.waitForWrites()
        XCTAssertFalse(monitor.canPrepare)
        monitor.prepare()
        await monitor.arm()
        monitor.tick()
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertTrue(monitor.sessions.isEmpty)
        XCTAssertEqual(camera.accessRequests, 0)
        XCTAssertEqual(prompts, 0)
        XCTAssertNotNil(monitor.error)
        available = true
        monitor.retryHistory()
        await monitor.waitForWrites()
        XCTAssertNil(monitor.error)
        try await camera.preparePreview(monitor)
        await monitor.arm()
        XCTAssertEqual(monitor.phase, .armed)
        XCTAssertEqual(source.starts, 1)
    }

    func testArchiveCannotReviveExpiredPhotoOrRestoreExpiredSoundsBetweenCleanups() throws {
        let db = try History(path: ":memory:", now: start)
        let watch = WatchSession(start: start, areas: [.couch])
        try db.begin(watch)
        try db.recordSound(.init(kind: .bark, time: t(12)), session: watch.id)
        try db.record([visit(watch.id)], session: watch.id, at: t(50), ending: true)
        let row = try XCTUnwrap(db.visits(now: t(60)).first)
        XCTAssertTrue(row.hasExitPhoto)
        XCTAssertEqual(row.photo, Data([1]))
        XCTAssertEqual(row.exitPhoto, Data([2]))
        let archive = 86400.0 + 20
        try db.updateSession(watch.id, action: .archive, now: t(archive))
        XCTAssertTrue(row.photo.isEmpty)
        XCTAssertNil(row.exitPhoto)
        XCTAssertEqual(try db.sessions().first?.sounds.count, 1)
        XCTAssertThrowsError(try db.updateSession(watch.id, action: .restore, now: t(archive + 7 * 86400)))
        XCTAssertTrue(try db.sessions().isEmpty)
    }

    func testHistoryMetadataDoesNotRetainJPEGsOrKeepFileLocked() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let row: Visit
        do {
            let db = try History(path: file.path, now: start)
            try db.save(visit(UUID()))
            row = try XCTUnwrap(db.visits(now: t(30)).first)
            XCTAssertTrue(row.hasExitPhoto)
        }
        XCTAssertTrue(row.photo.isEmpty)
        XCTAssertNil(row.exitPhoto)
        let db = try History(path: file.path, now: t(31))
        let fresh = try XCTUnwrap(db.visits(now: t(32)).first)
        XCTAssertEqual(fresh.photo, Data([1]))
        XCTAssertEqual(fresh.exitPhoto, Data([2]))
        try db.delete(fresh.id)
        XCTAssertTrue(fresh.photo.isEmpty)
        XCTAssertNil(fresh.exitPhoto)
    }

    func testOutsideReadingsNeverDoubleCountConfirmedVisits() {
        var watch = WatchSession(start: start, end: t(50), areas: [.couch])
        for second in stride(from: 4, through: 22, by: 2) {
            watch.recordLocation(.off, at: t(Double(second)), interval: .two)
        }
        watch.recordLocation(.unknown, at: t(24), interval: .two)
        XCTAssertEqual(watch.outside, [DateInterval(start: t(4), end: t(24))])
        let report = SessionReview(watch, visits: [visit(watch.id)], now: t(60))
        XCTAssertEqual(report.outside, [DateInterval(start: t(4), end: t(10)), DateInterval(start: t(20), end: t(24))])
        XCTAssertEqual(report.breakdown.map(\.name), ["Couch", "Other place", "Not detected"])
        XCTAssertEqual(report.breakdown.map(\.seconds), [10, 10, 30])
        XCTAssertEqual(report.cursor(for: .time(t(22))).title, "Other place")
        XCTAssertNil(report.cursor(for: .time(t(22))).event)
        XCTAssertEqual(report.cursor(for: .time(t(24))).title, "Not detected")
        watch.outside = nil
        let older = SessionReview(watch, visits: [visit(watch.id)], now: t(60))
        XCTAssertEqual(older.breakdown.map(\.name), ["Couch", "Other time"])
        XCTAssertEqual(older.breakdown.map(\.seconds), [10, 40])
    }

    func testTimelineFreezesThenSkipsPausedMinutesOnBothTracks() throws {
        var watch = WatchSession(start: start, areas: [.couch])
        let first = visit(watch.id)
        watch.pause(at: t(25))
        for now in [t(25), t(100), t(145)] {
            let chart = VisitTimeline(visits: [first], now: now, window: watch)
            XCTAssertEqual(chart.end, t(25))
            XCTAssertEqual(chart.duration, 25)
            XCTAssertEqual(chart.tick(1), t(25))
            XCTAssertEqual(chart.intervals.first?.offset, 0.4)
            XCTAssertEqual(chart.intervals.first?.width, 0.4)
            XCTAssertEqual(chart.fraction(at: t(20)), 0.8)
        }
        watch.resume(at: t(145))
        watch.pause(at: t(150))
        watch.resume(at: t(210))
        let second = Visit(id: UUID(), session: watch.id, start: t(215), lastSeen: t(218),
                           end: t(220), reason: .exit, photo: Data([3]))
        let chart = VisitTimeline(visits: [first, second], now: t(230), window: watch)
        XCTAssertEqual(chart.duration, 50)
        XCTAssertEqual(chart.tick(0.5), t(145))
        XCTAssertEqual(chart.tick(0.6), t(210))
        XCTAssertEqual(chart.tick(0.7), t(215))
        XCTAssertEqual(chart.tick(1), t(230))
        XCTAssertEqual(chart.intervals.last?.offset, 0.7)
        XCTAssertEqual(chart.intervals.last?.width, 0.1)
        let sounds = [DogSound(kind: .bark, time: t(215))]
        XCTAssertEqual(SoundMarker.layout(sounds, chart: chart, width: 200).first?.x, 140)
    }

    func testPauseExcludesInactiveTimeAndSurvivesReopening() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        var watch = WatchSession(start: start, areas: [.couch])
        do {
            let history = try History(path: path.path, now: start)
            try history.begin(watch)
            watch.recordLocation(.off, at: t(9), interval: .ten)
            watch.pause(at: t(10))
            let paused = SessionReview(watch, visits: [], now: t(30))
            XCTAssertEqual(paused.activeDuration, 10)
            XCTAssertEqual(paused.locationLabel(at: t(19)), "Paused")
            XCTAssertEqual(paused.outside.first?.duration, 1)
            watch.resume(at: t(40))
            watch.pause(at: t(50))
            watch.resume(at: t(60))
            try history.record([], session: watch.id, at: t(70), ending: true, outside: watch.outside, pauses: watch.pauses)
        }
        let history = try History(path: path.path, now: t(80))
        let saved = try XCTUnwrap(history.sessions().first)
        XCTAssertEqual(saved.pauses, watch.pauses)
        let report = SessionReview(saved, visits: [], now: t(80))
        XCTAssertEqual(report.activeDuration, 30)
        XCTAssertEqual(report.breakdown.map(\.seconds), [0,1,29])
        XCTAssertEqual(report.locationLabel(at: t(60)), "Not detected")
    }

    func testOutsideSamplesExpireAndClipToSession() {
        var watch = WatchSession(start: start, areas: [.couch])
        watch.recordLocation(.off, at: t(4), interval: .two)
        watch.recordLocation(.off, at: t(18), interval: .ten)
        let report = SessionReview(watch, visits: [], now: t(20))
        XCTAssertEqual(report.outside, [DateInterval(start: t(4), end: t(8)), DateInterval(start: t(18), end: t(20))])
        XCTAssertEqual(report.breakdown.map(\.seconds), [0, 6, 14])
    }

    func testArchiveSurvivesReopenAndDeleteRemovesOnlySelectedSession() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var watch = WatchSession(start: start, areas: [.couch])
        do {
            let history = try History(path: file.path, now: start)
            try history.begin(watch)
            XCTAssertThrowsError(try history.updateSession(watch.id, action: .delete))
            XCTAssertThrowsError(try history.updateSession(watch.id, action: .archive))
            watch.recordLocation(.off, at: t(24), interval: .two)
            try history.record([visit(watch.id)], session: watch.id, at: t(50), ending: true, outside: watch.outside)
            try history.updateSession(watch.id, action: .archive, now: t(55))
        }
        let history = try History(path: file.path, now: t(60))
        let visits = try history.visits(now: t(60))
        XCTAssertEqual(visits.first?.photo, Data([1]))
        XCTAssertEqual(visits.first?.exitPhoto, Data([2]))
        let archived = try XCTUnwrap(history.catalog(visits: visits).first)
        XCTAssertTrue(archived.archived)
        XCTAssertEqual(archived.outside, watch.outside)
        let day = 86400.0
        let saved = try history.visits(now: t(day * 6))
        let review = SessionReview(archived, visits: saved, now: t(day * 6))
        XCTAssertEqual(review.chart.intervals.first?.visit.exitPhoto, Data([2]))
        XCTAssertEqual(review.chart.total, 10)
        try history.updateSession(watch.id, action: .restore, now: t(day * 6))
        XCTAssertTrue(try XCTUnwrap(history.visits(now: t(day * 6 + 1)).first).visible(at: t(day * 6 + 1)))
        XCTAssertEqual(try history.catalog(visits: visits).first?.archived, false)
        let empty = WatchSession(start: t(61), areas: [.couch])
        try history.begin(empty)
        try history.record([], session: empty.id, at: t(80), ending: true)
        try history.updateSession(empty.id, action: .archive, now: t(80))
        try history.updateSession(watch.id, action: .delete)
        XCTAssertTrue(try history.visits(now: t(90)).isEmpty)
        XCTAssertEqual(try history.catalog(visits: []).map(\.id), [empty.id])
        try history.purge(now: t(80 + 7 * day - 1))
        XCTAssertEqual(try history.sessions().count, 1)
        try history.purge(now: t(80 + 7 * day))
        XCTAssertTrue(try history.catalog(visits: []).isEmpty)
    }

    func testOneBarkPhotoPerEpisodeAndSessionRetention() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let watch = WatchSession(start: start, areas: [.couch])
        let photo: DogSound.Photo
        let jpeg = Data([1, 2, 3])
        do {
            let history = try History(path: path.path, now: start)
            try history.begin(watch)
            try history.recordSound(.init(kind: .bark, time: t(1)), session: watch.id)
            try history.recordSound(.init(kind: .howl, time: t(4)), session: watch.id)
            photo = try XCTUnwrap(history.saveBarkPhoto(session: watch.id, episode: t(1), captured: t(2), jpeg: jpeg))
            XCTAssertNil(try history.saveBarkPhoto(session: watch.id, episode: t(1), captured: t(3), jpeg: Data([4])))
            XCTAssertNil(try history.saveBarkPhoto(session: watch.id, episode: t(4), captured: t(4), jpeg: jpeg))
            try history.record([], session: watch.id, at: t(10), ending: true)
        }
        do {
            let db = try History(path: path.path, now: t(20))
            XCTAssertEqual(try db.sessions().first?.sounds.first?.photo, photo)
            XCTAssertEqual(try db.barkPhoto(photo.id, now: t(30)), jpeg)
            XCTAssertNil(try db.barkPhoto(photo.id, now: t(86410)))
            try db.updateSession(watch.id, action: .archive, now: t(31))
            XCTAssertNil(try db.barkPhoto(photo.id, now: t(32)))
            XCTAssertEqual(try db.barkPhoto(photo.id, includeArchived: true, now: t(86410)), jpeg)
            try db.updateSession(watch.id, action: .restore, now: t(86420))
            XCTAssertEqual(try db.barkPhoto(photo.id, now: t(86425)), jpeg)
            try db.updateSession(watch.id, action: .delete, now: t(86430))
            XCTAssertNil(try db.barkPhoto(photo.id, includeArchived: true, now: t(86431)))
        }
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT count(*) FROM bark_photos", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 0)
    }

    func testBarkTimestampsSurviveSoundMigration() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let watch = WatchSession(start: start, areas: [.couch])
        do {
            let history = try History(path: path.path, now: start)
            try history.begin(watch)
            try history.record([], session: watch.id, at: t(20), ending: true)
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            DROP TABLE dog_sounds;
            CREATE TABLE barks(session TEXT NOT NULL, time REAL NOT NULL, PRIMARY KEY(session,time));
            INSERT INTO barks VALUES('\(watch.id.uuidString)',\(t(10).timeIntervalSince1970));
            ALTER TABLE sessions DROP COLUMN pauses;
            PRAGMA user_version=3;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        for _ in 0..<2 {
            let history = try History(path: path.path, now: t(30))
            XCTAssertEqual(try history.sessions().first?.sounds, [DogSound(kind: .bark, time: t(10))])
        }
    }

    func testExistingArchiveGetsAWeekFromMigrationOnlyOnce() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let watch = WatchSession(start: start, areas: [.couch])
        do {
            let history = try History(path: path.path, now: start)
            try history.begin(watch)
            try history.record([visit(watch.id)], session: watch.id, at: t(30), ending: true)
        }
        var sqlite: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &sqlite), SQLITE_OK)
        let sql = """
            DROP TABLE archived_sessions;
            CREATE TABLE archived_sessions(id TEXT PRIMARY KEY);
            INSERT INTO archived_sessions VALUES('\(watch.id.uuidString)');
            ALTER TABLE sessions DROP COLUMN pauses;
            PRAGMA user_version=2;
            """
        XCTAssertEqual(sqlite3_exec(sqlite, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(sqlite)
        do {
            let history = try History(path: path.path, now: t(120))
            XCTAssertEqual(try history.catalog(visits: history.visits(now: t(120))).first?.archived, true)
        }
        let history = try History(path: path.path, now: t(600000))
        XCTAssertEqual(try history.visits(now: t(604919)).first?.exitPhoto, Data([2]))
        XCTAssertTrue(try history.visits(now: t(604920)).isEmpty)
        XCTAssertTrue(try history.sessions().isEmpty)
    }

    func testArchiveExpiryAndRestorationAfterRestart() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let watches = (0..<3).map { _ in WatchSession(start: start, areas: [.couch]) }
        do {
            let history = try History(path: path.path, now: start)
            for watch in watches {
                try history.begin(watch)
                try history.record([visit(watch.id)], session: watch.id, at: t(30), ending: true)
            }
            for watch in watches.prefix(2) {
                try history.updateSession(watch.id, action: .archive, now: t(40))
            }
        }
        let history = try History(path: path.path, now: t(90000))
        XCTAssertEqual(try history.visits(now: t(90000)).count, 2)
        try history.updateSession(watches[0].id, action: .restore, now: t(90000))
        XCTAssertEqual(try history.visits(now: t(176399)).count, 2)
        XCTAssertEqual(try history.visits(now: t(176400)).count, 1)
        let retained = try XCTUnwrap(history.visits(now: t(604839)).first)
        XCTAssertEqual(retained.photo, Data([1]))
        XCTAssertFalse(retained.visible(at: t(604840)))
        XCTAssertTrue(try history.visits(now: t(604840)).isEmpty)
        XCTAssertTrue(try history.sessions().isEmpty)
    }

    func testLegacyVisitOnlySessionCanBeArchivedAndRemoved() throws {
        let history = try History(path: ":memory:", now: start)
        let legacy = visit(UUID())
        try history.save(legacy)
        try history.updateSession(legacy.session, action: .archive, now: t(40))
        let session = try XCTUnwrap(history.catalog(visits: history.visits(now: t(50))).first)
        XCTAssertTrue(session.estimated && session.archived)
        XCTAssertNil(session.outside)
        try history.updateSession(legacy.session, action: .delete)
        XCTAssertTrue(try history.visits(now: t(50)).isEmpty)
    }

    @MainActor func testUntilAcrossMidnightAndTimeSpentPreparing() throws {
        let date = DateComponents(year: 2026, month: 12, day: 28, hour: 23, minute: 58, second: 40)
        let now = try XCTUnwrap(WatchTimer.calendar.date(from: date))
        let end = try XCTUnwrap(WatchTimer.nextStop(hour: 0, minute: 5, after: now))
        XCTAssertEqual(end.timeIntervalSince(now), 380)
        XCTAssertEqual(end.warsaw, "00:05")
        XCTAssertNil(WatchTimer.nextStop(hour: 23, minute: 55, after: now))
        XCTAssertNil(WatchTimer.nextStop(hour: 5, minute: 59, after: now))
        let length = Monitor.SessionLength.until(end)
        XCTAssertEqual(length.timer(at: now.addingTimeInterval(80))?.remaining(), 300)
        XCTAssertNil(length.timer(at: end))
        XCTAssertNil(length.timer(at: end.addingTimeInterval(-21601)))
        let instant = ContinuousClock.now
        let timer = WatchTimer(seconds: 300.1, now: instant)
        XCTAssertEqual(timer.remaining(at: instant), 301)
        XCTAssertEqual(timer.remaining(at: instant + .seconds(301)), 0)
        XCTAssertEqual(WatchTimer(seconds: 99999, now: instant).remaining(at: instant), 21600)
    }
}
