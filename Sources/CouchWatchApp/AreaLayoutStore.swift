import Foundation
import CouchWatch

/// Layouts are scoped to a camera and resolution. Older versions stored just
/// a seat, then a list of areas sharing the same default Couch ID across cameras.
struct AreaLayoutStore {
    struct Layout {
        let areas: [WatchArea]
        var replacementForDefaultAlert: UUID?
    }

    let defaults: UserDefaults

    var lastKey: String? { defaults.string(forKey: "lastAreaLayout") }

    func lastLayout() -> Layout? {
        lastKey.flatMap { savedLayout(for: $0) }
    }

    func layout(for key: String, accent: Int) -> Layout {
        if let saved = savedLayout(for: key) { return saved }

        var couch = WatchArea(name: "Couch", color: accent, seat: Seat())
        if let data = defaults.data(forKey: key),
           let seat = try? JSONDecoder().decode(Seat.self, from: data), seat.valid {
            couch.seat = seat
        }
        return Layout(areas: [couch], replacementForDefaultAlert: lastKey == nil ? couch.id : nil)
    }

    func save(_ areas: [WatchArea], for key: String) {
        guard WatchArea.valid(areas), let data = try? JSONEncoder().encode(areas) else { return }
        defaults.set(data, forKey: "areas." + key)
        defaults.set(key, forKey: "lastAreaLayout")
    }

    private func savedLayout(for key: String) -> Layout? {
        let storageKey = "areas." + key
        guard let data = defaults.data(forKey: storageKey),
              var areas = try? JSONDecoder().decode([WatchArea].self, from: data),
              WatchArea.valid(areas) else { return nil }

        guard let index = areas.firstIndex(where: { $0.id == WatchArea.couch.id }) else {
            return Layout(areas: areas)
        }
        let old = areas[index]
        areas[index] = WatchArea(name: old.name, color: old.color, seat: old.seat, icon: old.icon)
        // Migrating another camera must not change the last selected layout
        // or move its alert to this camera.
        if let encoded = try? JSONEncoder().encode(areas) {
            defaults.set(encoded, forKey: storageKey)
            if key == lastKey {
                return Layout(areas: areas, replacementForDefaultAlert: areas[index].id)
            }
        }
        return Layout(areas: areas)
    }
}
