import Foundation
import SQLite3

// Use on a single serial executor. The connection owns the store until it closes.
public final class History {
    private var db: OpaquePointer?
    private let photoCache = NSCache<NSString, NSData>()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var failure: NSError {
        if let db, [SQLITE_BUSY, SQLITE_LOCKED].contains(sqlite3_errcode(db)) {
            return NSError(domain: "CouchWatch.History", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "History is in use. Quit the other copy of CouchWatch and try again."
            ])
        }
        return NSError(domain: "CouchWatch.History", code: 1, userInfo: [
            NSLocalizedDescriptionKey: db.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open visit history."
        ])
    }

    public init(path: String, now: Date = Date()) throws {
        photoCache.countLimit = 24
        photoCache.totalCostLimit = 8 * 1024 * 1024
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw failure }
        // Take ownership before migration or crash recovery. Exclusive locking
        // mode keeps the file lock across commits and releases it on exit.
        try statement("PRAGMA locking_mode=EXCLUSIVE") { q in
            guard sqlite3_step(q) == SQLITE_ROW,
                  String(cString: sqlite3_column_text(q, 0)) == "exclusive" else { throw failure }
        }
        try execute("BEGIN EXCLUSIVE")
        try execute("COMMIT")
        try execute("PRAGMA foreign_keys = ON")
        try statement("PRAGMA secure_delete = ON") { q in
            guard sqlite3_step(q) == SQLITE_ROW, sqlite3_column_int(q, 0) == 1 else { throw failure }
        }
        try execute("""
            CREATE TABLE IF NOT EXISTS visits(
                id TEXT PRIMARY KEY, session TEXT NOT NULL, start REAL NOT NULL,
                seen REAL NOT NULL, end REAL, reason TEXT, photo BLOB NOT NULL
            )
            """)
        let version = try statement("PRAGMA user_version") { q -> Int32 in
            guard sqlite3_step(q) == SQLITE_ROW else { throw failure }
            return sqlite3_column_int(q, 0)
        }
        if version == 0 {
            try transaction {
                try execute("ALTER TABLE visits ADD COLUMN area BLOB")
                try execute("ALTER TABLE visits ADD COLUMN exitPhoto BLOB")
                try execute("CREATE TABLE sessions(id TEXT PRIMARY KEY, start REAL NOT NULL, seen REAL NOT NULL, end REAL, areas BLOB NOT NULL)")
                try execute("PRAGMA user_version=1")
            }
        }
        if version < 2 {
            try transaction {
                try execute("ALTER TABLE sessions ADD COLUMN outside BLOB")
                try execute("PRAGMA user_version=2")
            }
        }
        // Legacy sessions consist of visits only, so archive by ID independently.
        try execute("CREATE TABLE IF NOT EXISTS archived_sessions(id TEXT PRIMARY KEY)")
        if version < 3 {
            try transaction {
                try execute("ALTER TABLE archived_sessions ADD COLUMN expires REAL")
                try execute("ALTER TABLE archived_sessions ADD COLUMN hidden INTEGER NOT NULL DEFAULT 1")
                // Earlier builds didn't record the archive date. Give existing archives a full week.
                try execute("UPDATE archived_sessions SET expires=?") {
                    sqlite3_bind_double($0, 1, now.timeIntervalSince1970 + 7 * 86400)
                }
                try execute("PRAGMA user_version=3")
            }
        }
        if version < 4 {
            try transaction {
                // Version 3 stored only bark timestamps. Some earlier databases had no audio table.
                try execute("CREATE TABLE IF NOT EXISTS barks(session TEXT NOT NULL, time REAL NOT NULL, PRIMARY KEY(session,time))")
                try execute("CREATE TABLE IF NOT EXISTS dog_sounds(session TEXT NOT NULL, time REAL NOT NULL, kind TEXT NOT NULL, PRIMARY KEY(session,time))")
                try execute("INSERT OR IGNORE INTO dog_sounds SELECT session,time,'bark' FROM barks")
                try execute("DROP TABLE barks")
                try execute("PRAGMA user_version=4")
            }
        }
        if version < 5 {
            try transaction {
                try execute("""
                    CREATE TABLE IF NOT EXISTS bark_photos(
                        id TEXT NOT NULL UNIQUE, session TEXT NOT NULL, time REAL NOT NULL,
                        captured REAL NOT NULL, jpeg BLOB NOT NULL,
                        PRIMARY KEY(session,time),
                        FOREIGN KEY(session,time) REFERENCES dog_sounds(session,time) ON DELETE CASCADE
                    )
                    """)
                try execute("PRAGMA user_version=5")
            }
        }
        if version < 6 {
            try transaction {
                try execute("""
                    CREATE TABLE IF NOT EXISTS sound_clips(
                        id TEXT NOT NULL UNIQUE, session TEXT NOT NULL, time REAL NOT NULL, wav BLOB NOT NULL,
                        PRIMARY KEY(session,time),
                        FOREIGN KEY(session,time) REFERENCES dog_sounds(session,time) ON DELETE CASCADE
                    )
                    """)
                try execute("PRAGMA user_version=6")
            }
        }
        if version < 7 {
            try transaction {
                try execute("ALTER TABLE sessions ADD COLUMN pauses BLOB")
                try execute("PRAGMA user_version=7")
            }
        }
        // Talk timestamps have no media relationship. Older builds can still
        // read dog_sounds without encountering an unknown classification.
        try execute("""
            CREATE TABLE IF NOT EXISTS talk_times(
                session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                time REAL NOT NULL, PRIMARY KEY(session,time)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS video_times(
                session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                time REAL NOT NULL, PRIMARY KEY(session,time)
            )
            """)
        try transaction {
            // Media and talk markers commit independently of the heartbeat.
            // Include the latest durable event, also for older databases.
            try execute("""
                UPDATE sessions SET end=MAX(seen,
                    COALESCE((SELECT MAX(time) FROM dog_sounds WHERE session=sessions.id), seen),
                    COALESCE((SELECT MAX(time) FROM video_times WHERE session=sessions.id), seen),
                    COALESCE((SELECT MAX(time) FROM talk_times WHERE session=sessions.id), seen),
                    COALESCE((SELECT MAX(captured) FROM bark_photos WHERE session=sessions.id), seen),
                    COALESCE((SELECT MAX(seen) FROM visits WHERE session=sessions.id), seen))
                WHERE end IS NULL
                """)
            try execute("UPDATE visits SET end=seen, reason='interrupted' WHERE end IS NULL")
        }
        try purge(now: now)
    }

    deinit { sqlite3_close(db) }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var ptr: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &ptr, nil) == SQLITE_OK, let ptr else { throw failure }
        defer { sqlite3_finalize(ptr) }
        return try body(ptr)
    }

    private func execute(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }) throws {
        try statement(sql) { query in
            bind(query)
            guard sqlite3_step(query) == SQLITE_DONE else { throw failure }
        }
    }

    private func blob(_ data: Data, _ q: OpaquePointer, _ index: Int32) {
        _ = data.withUnsafeBytes { sqlite3_bind_blob(q, index, $0.baseAddress, Int32($0.count), transient) }
    }

    private func data(_ q: OpaquePointer, _ index: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(q, index) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, index)))
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func begin(_ session: WatchSession) throws {
        let areas = try JSONEncoder().encode(session.areas)
        try execute("INSERT INTO sessions(id,start,seen,areas,outside) VALUES(?,?,?,?,?)") { q in
            sqlite3_bind_text(q, 1, session.id.uuidString, -1, transient)
            sqlite3_bind_double(q, 2, session.start.timeIntervalSince1970)
            sqlite3_bind_double(q, 3, session.start.timeIntervalSince1970)
            blob(areas, q, 4)
            blob(Data("[]".utf8), q, 5)
        }
    }

    private func requireSessionWrite() throws {
        guard sqlite3_changes(db) == 1 else {
            throw NSError(domain: "CouchWatch.History", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "History couldn’t save this event. Check that the session is still active."
            ])
        }
    }

    public func record(_ changes: [Visit], session: UUID, at date: Date, ending: Bool = false,
                       outside: [DateInterval]? = nil, pauses: [WatchSession.Pause]? = nil) throws {
        try transaction {
            for visit in changes { try save(visit) }
            let spans = try outside.map { try JSONEncoder().encode($0) }
            let breaks = try pauses.map { try JSONEncoder().encode($0) }
            try execute("UPDATE sessions SET seen=MAX(seen,?), end=?, outside=COALESCE(?,outside), pauses=COALESCE(?,pauses) WHERE id=? AND end IS NULL") { q in
                sqlite3_bind_double(q, 1, date.timeIntervalSince1970)
                if ending { sqlite3_bind_double(q, 2, date.timeIntervalSince1970) }
                if let spans { blob(spans, q, 3) }
                if let breaks { blob(breaks, q, 4) }
                sqlite3_bind_text(q, 5, session.uuidString, -1, transient)
            }
            try requireSessionWrite()
            if ending {
                // Never commit a finished session with an unexpirable open visit.
                try execute("UPDATE visits SET end=seen, reason='interrupted' WHERE session=? AND end IS NULL") {
                    sqlite3_bind_text($0, 1, session.uuidString, -1, transient)
                }
            }
        }
    }

    public func recordSound(_ sound: DogSound, session: UUID) throws {
        if sound.kind.isMessage {
            let table = sound.kind == .video ? "video_times" : "talk_times"
            try execute("INSERT INTO \(table) SELECT id,?2 FROM sessions WHERE id=?1 AND end IS NULL AND start<=?2") {
                sqlite3_bind_text($0, 1, session.uuidString, -1, transient)
                sqlite3_bind_double($0, 2, sound.time.timeIntervalSince1970)
            }
            return try requireSessionWrite()
        }
        try execute("INSERT OR IGNORE INTO dog_sounds SELECT id,?2,?3 FROM sessions WHERE id=?1 AND end IS NULL AND start<=?2") {
            sqlite3_bind_text($0, 1, session.uuidString, -1, transient)
            sqlite3_bind_double($0, 2, sound.time.timeIntervalSince1970)
            sqlite3_bind_text($0, 3, sound.kind.rawValue, -1, transient)
        }
        try requireSessionWrite()
    }

    public func saveBarkPhoto(session: UUID, episode: Date, captured: Date, jpeg: Data) throws -> DogSound.Photo? {
        guard !jpeg.isEmpty else { return nil }
        let photo = DogSound.Photo(id: UUID(), time: captured)
        try execute("""
            INSERT OR IGNORE INTO bark_photos(id,session,time,captured,jpeg)
            SELECT ?1,s.session,s.time,?4,?5 FROM dog_sounds s JOIN sessions w ON w.id=s.session
            WHERE s.session=?2 AND s.time=?3 AND s.kind='bark' AND w.end IS NULL AND w.start<=?4
            """) { q in
            sqlite3_bind_text(q, 1, photo.id.uuidString, -1, transient)
            sqlite3_bind_text(q, 2, session.uuidString, -1, transient)
            sqlite3_bind_double(q, 3, episode.timeIntervalSince1970)
            sqlite3_bind_double(q, 4, captured.timeIntervalSince1970)
            blob(jpeg, q, 5)
        }
        return sqlite3_changes(db) == 1 ? photo : nil
    }

    public func barkPhoto(_ id: UUID, includeArchived: Bool = false, now: Date = Date()) throws -> Data? {
        try soundMedia(id, clip: false, includeArchived: includeArchived, now: now)
    }

    public func saveSoundClip(session: UUID, episode: Date, wav: Data) throws -> UUID? {
        guard !wav.isEmpty, wav.count <= 160_044 else { return nil }
        let id = UUID()
        try execute("""
            INSERT OR IGNORE INTO sound_clips(id,session,time,wav)
            SELECT ?1,s.session,s.time,?4 FROM dog_sounds s JOIN sessions w ON w.id=s.session
            WHERE s.session=?2 AND s.time=?3 AND w.end IS NULL
            """) { q in
            sqlite3_bind_text(q, 1, id.uuidString, -1, transient)
            sqlite3_bind_text(q, 2, session.uuidString, -1, transient)
            sqlite3_bind_double(q, 3, episode.timeIntervalSince1970)
            blob(wav, q, 4)
        }
        return sqlite3_changes(db) == 1 ? id : nil
    }

    public func soundClip(_ id: UUID, includeArchived: Bool = false, now: Date = Date()) throws -> Data? {
        try soundMedia(id, clip: true, includeArchived: includeArchived, now: now)
    }

    private func soundMedia(_ id: UUID, clip: Bool, includeArchived: Bool, now: Date) throws -> Data? {
        let source = clip ? "p.wav FROM sound_clips" : "p.jpeg FROM bark_photos"
        return try statement("""
            SELECT \(source) p JOIN sessions w ON w.id=p.session
            LEFT JOIN archived_sessions a ON a.id=w.id
            WHERE p.id=?1 AND (?2 OR COALESCE(a.hidden,0)=0)
              AND (w.end IS NULL OR COALESCE(a.expires,w.end+86400)>?3)
            """) { q in
            sqlite3_bind_text(q, 1, id.uuidString, -1, transient)
            sqlite3_bind_int(q, 2, includeArchived ? 1 : 0)
            sqlite3_bind_double(q, 3, now.timeIntervalSince1970)
            switch sqlite3_step(q) {
            case SQLITE_ROW: return data(q, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    public func sessions() throws -> [WatchSession] {
        var sounds: [UUID:[DogSound]] = [:]
        try statement("""
            SELECT s.session,s.time,s.kind,p.id,p.captured,c.id FROM dog_sounds s
            LEFT JOIN sound_clips c ON c.session=s.session AND c.time=s.time
            LEFT JOIN bark_photos p ON p.session=s.session AND p.time=s.time
            UNION ALL
            SELECT session,time,'talk',NULL,NULL,NULL FROM talk_times
            UNION ALL
            SELECT session,time,'video',NULL,NULL,NULL FROM video_times
            ORDER BY 1,2
            """) { q in
            var result = sqlite3_step(q)
            while result == SQLITE_ROW {
                guard let id = UUID(uuidString: String(cString: sqlite3_column_text(q,0))) else { throw failure }
                guard let kind = DogSound.Kind(rawValue: String(cString: sqlite3_column_text(q,2))) else { throw failure }
                let time = Date(timeIntervalSince1970: sqlite3_column_double(q,1))
                var sound = DogSound(kind: kind, time: time)
                if let text = sqlite3_column_text(q, 3), let photoID = UUID(uuidString: String(cString: text)) {
                    sound.photo = .init(id: photoID, time: Date(timeIntervalSince1970: sqlite3_column_double(q, 4)))
                }
                if let text = sqlite3_column_text(q, 5) { sound.clipID = UUID(uuidString: String(cString: text)) }
                sounds[id, default: []].append(sound)
                result = sqlite3_step(q)
            }
            guard result == SQLITE_DONE else { throw failure }
        }
        return try statement("SELECT id,start,end,areas,outside,pauses FROM sessions ORDER BY start DESC") { q in
            var result: [WatchSession] = []
            while true {
                switch sqlite3_step(q) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    guard let id = UUID(uuidString: String(cString: sqlite3_column_text(q,0))),
                          let encoded = data(q,3) else { throw failure }
                    var session = WatchSession(id: id, start: Date(timeIntervalSince1970: sqlite3_column_double(q,1)),
                        end: sqlite3_column_type(q,2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(q,2)),
                        areas: try JSONDecoder().decode([WatchArea].self, from: encoded))
                    session.outside = try data(q, 4).map { try JSONDecoder().decode([DateInterval].self, from: $0) }
                    if let encoded = data(q, 5) { session.pauses = try JSONDecoder().decode([WatchSession.Pause].self, from: encoded) }
                    session.sounds = sounds[id] ?? []
                    result.append(session)
                default: throw failure
                }
            }
        }
    }

    public func catalog(visits: [Visit]) throws -> [WatchSession] {
        var all = WatchSession.catalog(try sessions(), visits: visits)
        let archived = try statement("SELECT id FROM archived_sessions WHERE hidden=1") { q in
            var ids = Set<UUID>()
            while true {
                switch sqlite3_step(q) {
                case SQLITE_DONE: return ids
                case SQLITE_ROW:
                    guard let id = UUID(uuidString: String(cString: sqlite3_column_text(q, 0))) else { throw failure }
                    ids.insert(id)
                default: throw failure
                }
            }
        }
        for i in all.indices { all[i].archived = archived.contains(all[i].id) }
        return all
    }

    public enum SessionAction { case archive, restore, delete }

    public func updateSession(_ id: UUID, action: SessionAction, now: Date = Date()) throws {
        func bindID(_ q: OpaquePointer) {
            sqlite3_bind_text(q, 1, id.uuidString, -1, transient)
        }
        var eligible = false
        try transaction {
            // Apply the original deadlines before archive or restore can extend
            // them. Commit the cleanup even when the target itself expired.
            if action != .delete { try purgeExpired(now: now) }
            // Validate against the stored state, including empty and legacy watches.
            let finished = try statement("""
                SELECT COUNT(*) > 0 AND COUNT(*) = COUNT(end) FROM (
                    SELECT end FROM sessions WHERE id=?1
                    UNION ALL SELECT end FROM visits WHERE session=?1
                )
                """) { q in
                bindID(q)
                guard sqlite3_step(q) == SQLITE_ROW else { throw failure }
                return sqlite3_column_int(q, 0) == 1
            }
            guard finished else { return }
            eligible = true
            switch action {
            case .archive:
                try execute("""
                    INSERT INTO archived_sessions(id,expires,hidden) VALUES(?,?,1)
                    ON CONFLICT(id) DO UPDATE SET expires=excluded.expires, hidden=1 WHERE hidden=0
                    """) { q in
                    bindID(q)
                    sqlite3_bind_double(q, 2, now.timeIntervalSince1970 + 7 * 86400)
                }
            case .restore:
                // A restored week-old visit must not vanish on the next refresh.
                try execute("UPDATE archived_sessions SET expires=?, hidden=0 WHERE id=? AND hidden=1") { q in
                    sqlite3_bind_double(q, 1, now.timeIntervalSince1970 + 86400)
                    sqlite3_bind_text(q, 2, id.uuidString, -1, transient)
                }
            case .delete:
                photoCache.removeAllObjects()
                try execute("DELETE FROM dog_sounds WHERE session=?", bind: bindID)
                try execute("DELETE FROM visits WHERE session=?", bind: bindID)
                try execute("DELETE FROM sessions WHERE id=?", bind: bindID)
                try execute("DELETE FROM archived_sessions WHERE id=?", bind: bindID)
            }
        }
        guard eligible else {
            throw NSError(domain: "CouchWatch.History", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Only finished sessions still in History can be changed."
            ])
        }
    }

    public func save(_ visit: Visit) throws {
        let entry = visit.photo, exit = visit.exitPhoto
        guard !entry.isEmpty else { throw NSError(domain: "CouchWatch.Photo", code: 1) }
        let area = try JSONEncoder().encode(visit.area)
        try execute("""
            INSERT INTO visits(id, session, start, seen, end, reason, photo, area, exitPhoto) VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET seen=excluded.seen, end=excluded.end, reason=excluded.reason, exitPhoto=excluded.exitPhoto
            """) { q in
            sqlite3_bind_text(q, 1, visit.id.uuidString, -1, transient)
            sqlite3_bind_text(q, 2, visit.session.uuidString, -1, transient)
            sqlite3_bind_double(q, 3, visit.start.timeIntervalSince1970)
            sqlite3_bind_double(q, 4, visit.lastSeen.timeIntervalSince1970)
            if let end = visit.end { sqlite3_bind_double(q, 5, end.timeIntervalSince1970) }
            if let reason = visit.reason { sqlite3_bind_text(q, 6, reason.rawValue, -1, transient) }
            blob(entry, q, 7)
            blob(area, q, 8)
            if let exit { blob(exit, q, 9) }
        }
        if visit.end != nil { photoCache.removeObject(forKey: (visit.id.uuidString + "-end") as NSString) }
    }

    public func delete(_ id: UUID) throws {
        try execute("DELETE FROM visits WHERE id=? AND end IS NOT NULL") {
            sqlite3_bind_text($0, 1, id.uuidString, -1, transient)
        }
        photoCache.removeObject(forKey: id.uuidString as NSString)
        photoCache.removeObject(forKey: (id.uuidString + "-end") as NSString)
    }

    public func purge(now: Date) throws {
        try transaction { try purgeExpired(now: now) }
    }

    public func nextExpiry() throws -> Date? {
        try statement("""
            SELECT MIN(expiry) FROM (
                SELECT COALESCE(a.expires,s.end+86400) AS expiry FROM sessions s
                LEFT JOIN archived_sessions a ON a.id=s.id WHERE s.end IS NOT NULL
                UNION ALL
                SELECT COALESCE(a.expires,v.end+86400) FROM visits v
                LEFT JOIN archived_sessions a ON a.id=v.session WHERE v.end IS NOT NULL
            )
            """) { q in
            guard sqlite3_step(q) == SQLITE_ROW else { throw failure }
            guard sqlite3_column_type(q, 0) != SQLITE_NULL else { return nil }
            return Date(timeIntervalSince1970: sqlite3_column_double(q, 0))
        }
    }

    private func purgeExpired(now: Date) throws {
        for (table, key) in [("sessions", "id"), ("visits", "session")] {
            try execute("""
                DELETE FROM \(table) WHERE end IS NOT NULL AND COALESCE(
                    (SELECT expires FROM archived_sessions WHERE id=\(table).\(key)), end+86400
                ) <= ?
                """) { sqlite3_bind_double($0, 1, now.timeIntervalSince1970) }
            if sqlite3_changes(db) > 0 { photoCache.removeAllObjects() }
        }
        try execute("DELETE FROM dog_sounds WHERE session NOT IN (SELECT id FROM sessions)")
        try execute("""
            DELETE FROM archived_sessions WHERE id NOT IN (SELECT id FROM sessions)
                AND id NOT IN (SELECT session FROM visits)
            """)
    }

    // A Mac preview may have cached this photo before the archive committed.
    // Check the persisted visibility of both legacy and modern visits on every phone read.
    public func dashboardPhoto(_ id: UUID, now: Date = Date()) throws -> Data? {
        try statement("""
            SELECT v.photo FROM visits v
            LEFT JOIN archived_sessions a ON a.id=v.session
            LEFT JOIN sessions w ON w.id=v.session
            WHERE v.id=?1 AND COALESCE(a.hidden,0)=0
              AND (v.end IS NULL OR COALESCE(a.expires,v.end+86400)>?2)
              AND (w.end IS NULL OR COALESCE(a.expires,w.end+86400)>?2)
            """) { q in
            sqlite3_bind_text(q, 1, id.uuidString, -1, transient)
            sqlite3_bind_double(q, 2, now.timeIntervalSince1970)
            switch sqlite3_step(q) {
            case SQLITE_ROW: return data(q, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func visitPhoto(_ id: UUID, exit: Bool) -> Data? {
        let key = (id.uuidString + (exit ? "-end" : "")) as NSString
        if let cached = photoCache.object(forKey: key) { return cached as Data }
        let column = exit ? "exitPhoto" : "photo"
        let image: Data? = try? statement("SELECT \(column) FROM visits WHERE id=?") { q in
            sqlite3_bind_text(q, 1, id.uuidString, -1, transient)
            guard sqlite3_step(q) == SQLITE_ROW else { return nil }
            return data(q, 0)
        }
        if let image, image.count <= photoCache.totalCostLimit {
            photoCache.setObject(image as NSData, forKey: key, cost: image.count)
        }
        return image
    }

    public func visits(now: Date) throws -> [Visit] {
        try purge(now: now)
        return try statement("""
            SELECT id,session,start,seen,end,reason,area,exitPhoto IS NOT NULL,
                   (SELECT expires FROM archived_sessions WHERE id=visits.session)
            FROM visits ORDER BY start DESC
            """) { q in
            var result: [Visit] = []
            while true {
                switch sqlite3_step(q) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    func text(_ i: Int32) -> String { String(cString: sqlite3_column_text(q,i)) }
                    func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(q,i)) }
                    guard let id = UUID(uuidString: text(0)), let session = UUID(uuidString: text(1)) else { throw failure }
                    let open = sqlite3_column_type(q,4) == SQLITE_NULL
                    result.append(Visit(id: id, session: session, start: date(2), lastSeen: date(3),
                            end: open ? nil : date(4), reason: open ? nil : EndReason(rawValue:text(5)),
                            area: try data(q,6).map { try JSONDecoder().decode(WatchArea.self, from: $0) } ?? .couch,
                            retentionDeadline: sqlite3_column_type(q,8) == SQLITE_NULL ? nil : date(8),
                            store: self, storedExit: sqlite3_column_int(q,7) == 1))
                default: throw failure
                }
            }
        }
    }
}
