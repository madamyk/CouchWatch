/// The Mac can reach Tailscale before the dashboard is available. Pairing
/// survives a closed Safari tab, so it is distinct from recent contact.
struct PhoneSetupProgress {
    enum Step: Equatable {
        case done(String)
        case current(String)
        case waiting

        var complete: Bool {
            if case .done = self { return true }
            return false
        }
    }

    let mac: Step
    let access: Step
    let phone: Step
    let headline: String
    let showDone: Bool
    var readyForCheckIns: Bool { access.complete && phone.complete }
    var completed: Int { [mac, access, phone].filter(\.complete).count }

    @MainActor init(_ remote: Remote, manual: Bool = false) {
        let paired = remote.access?.csrf != nil
        if remote.reconnecting {
            mac = .current("Reconnecting")
            access = .waiting
        } else if remote.listening {
            mac = .done(manual ? "Saved" : "Connected")
            access = .done(manual ? "Running" : "On")
        } else if remote.starting {
            mac = .done(manual ? "Entered" : "Connected")
            access = .current(remote.approval == nil ? "Starting" : "Approval needed")
        } else if !manual && remote.detected != nil {
            mac = .done("Connected")
            access = .current("Next")
        } else {
            mac = .current(remote.checking ? "Checking" : "Next")
            access = .waiting
        }
        if paired {
            phone = .done("Paired")
        } else {
            phone = remote.listening ? .current("Next") : .waiting
        }
        showDone = paired && remote.listening && remote.access?.code == nil

        if remote.reconnecting || !paired {
            headline = "iPhone not connected"
        } else if remote.dashboardActive {
            headline = "iPhone connected"
        } else {
            headline = "iPhone paired · Dashboard inactive"
        }
    }
}
