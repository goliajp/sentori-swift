import Foundation

struct SentoriFlagClock {
    var wall: () -> TimeInterval
    /// Goes on while the device sleeps, and nobody can set it. Starts
    /// over at a reboot.
    var continuous: () -> TimeInterval
    /// Names the current boot. `nil` when the system does not say.
    var boot: () -> String? = { nil }

    static let system = Self(
        wall: { Date().timeIntervalSince1970 },
        continuous: { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 },
        boot: {
            var size = 0
            guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var name = [CChar](repeating: 0, count: size)
            guard sysctlbyname("kern.bootsessionuuid", &name, &size, nil, 0) == 0 else { return nil }
            return String(cString: name)
        }
    )
}

/// A point in time on both clocks of one boot.
struct SentoriFlagMoment {
    let wall: TimeInterval
    let continuous: TimeInterval

    init(wall: TimeInterval, continuous: TimeInterval) {
        self.wall = wall
        self.continuous = continuous
    }

    init(_ clock: SentoriFlagClock) {
        self.init(wall: clock.wall(), continuous: clock.continuous())
    }

    /// Seconds since then, by whichever clock went further.
    func elapsed(_ clock: SentoriFlagClock) -> TimeInterval {
        max(clock.wall() - wall, clock.continuous() - continuous)
    }

    /// The same moment when read back from disk. After a reboot only the
    /// wall clock still counts, and one that went backwards says nothing
    /// about how long ago it was.
    func restored(boot: String?, _ clock: SentoriFlagClock) -> Self {
        if let boot, boot == clock.boot() { return self }
        let elapsed = clock.wall() - wall
        return Self(
            wall: wall, continuous: elapsed < 0 ? -.infinity : clock.continuous() - elapsed)
    }
}

/// How long a response may be used, counted from the moment it was asked
/// for. The device clock is never compared with the server's timestamps.
struct SentoriFlagLease {
    let seconds: TimeInterval
    let asked: SentoriFlagMoment

    func isOver(_ clock: SentoriFlagClock) -> Bool { asked.elapsed(clock) >= seconds }

    func remaining(_ clock: SentoriFlagClock) -> TimeInterval { seconds - asked.elapsed(clock) }
}

/// The rules a device holds, never changed once built.
final class SentoriFlagSnapshot {
    let ruleset: SentoriFlagRuleset
    let lease: SentoriFlagLease

    init(ruleset: SentoriFlagRuleset, lease: SentoriFlagLease) {
        self.ruleset = ruleset
        self.lease = lease
    }
}
