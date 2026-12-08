import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac from sleeping when idle while agents work, the way `caffeinate -i` does, and lets it sleep again as
/// soon as they're done. The display may still sleep; closing the lid still sleeps the Mac.
@MainActor final class KeepAwake {
    private var assertion: IOPMAssertionID = 0
    private(set) var isHolding = false

    func update(_ wanted: Bool) {
        if wanted, !isHolding {
            var id: IOPMAssertionID = 0
            let made = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                   "Sayzen's agents are working" as CFString, &id)
            if made == kIOReturnSuccess { assertion = id; isHolding = true }
        } else if !wanted, isHolding {
            IOPMAssertionRelease(assertion); isHolding = false
        }
    }
}
