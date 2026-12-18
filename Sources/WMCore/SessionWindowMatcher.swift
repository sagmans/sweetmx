// Pure two-pass bijection matcher reconciling saved `WMSessionSnapshot` records with live windows.
//
// Separated from `SessionReplay.swift` so same-boot `(windowID, processID)` matching and non-PII
// `(bundleIdentifier, ordinal)` fallback matching remain isolated from workspace tree rebuilding.

/// Bijection established between saved snapshot windows and currently live windows.
struct WindowMatching {
    /// Saved `WindowID` -> matched live window.
    var liveBySavedID: [WindowID: SessionLiveWindow] = [:]
    /// Matched live `WindowID` -> saved `WindowRecord`.
    var recordByLiveID: [WindowID: WMSessionSnapshot.WindowRecord] = [:]
}

/// Deterministic saved-to-live window reconciliation helpers shared by `SessionReplay`.
enum SessionWindowMatcher {
    /// True only when both boot identifiers are valid ASCII boot UUIDs and match identically.
    static func isSameBootSession(snapshotBootID: String?, currentBootID: String?) -> Bool {
        guard let snapshotBootID, let currentBootID,
              SessionValidation.isValidBootSessionID(snapshotBootID),
              SessionValidation.isValidBootSessionID(currentBootID)
        else { return false }
        return snapshotBootID == currentBootID
    }

    /// Drops invalid or duplicate `WindowID`s while preserving caller discovery order.
    static func deduplicatedLiveWindows(_ liveWindows: [SessionLiveWindow]) -> [SessionLiveWindow] {
        var seen: Set<WindowID> = []
        var result: [SessionLiveWindow] = []
        result.reserveCapacity(liveWindows.count)
        for window in liveWindows {
            guard window.id.rawValue > 0, window.processID > 0, seen.insert(window.id).inserted else { continue }
            result.append(window)
        }
        return result
    }

    /// Matches saved windows to live windows in two deterministic passes:
    /// 1. Same-boot exact `(windowID, processID)` (plus case-insensitive bundle guard when both present).
    /// 2. Non-PII `(bundleIdentifier, ordinal)` fallback for cross-reboot or unambiguously restarted
    ///    apps, using `liveWindows` discovery order as the live ordinal.
    static func matchWindows(
        snapshot: WMSessionSnapshot,
        liveWindows: [SessionLiveWindow],
        liveByID: [WindowID: SessionLiveWindow],
        isSameBoot: Bool
    ) -> WindowMatching {
        var matching = WindowMatching()
        if isSameBoot {
            matchExactSameBoot(snapshot: snapshot, liveByID: liveByID, into: &matching)
        }
        matchByBundleOrdinal(
            snapshot: snapshot,
            liveWindows: liveWindows,
            isSameBoot: isSameBoot,
            into: &matching
        )
        return matching
    }

    /// Pass 1: exact same-boot `(windowID, processID)` matching guarded by bundle compatibility.
    private static func matchExactSameBoot(
        snapshot: WMSessionSnapshot,
        liveByID: [WindowID: SessionLiveWindow],
        into matching: inout WindowMatching
    ) {
        for saved in snapshot.windows.sorted(by: { $0.windowID < $1.windowID }) {
            guard let live = liveByID[saved.id],
                  live.processID == saved.processID,
                  bundlesCompatible(saved.bundleIdentifier, live.bundleIdentifier)
            else { continue }
            matching.liveBySavedID[saved.id] = live
            matching.recordByLiveID[live.id] = saved
        }
    }

    /// Pass 2: non-PII `(bundleIdentifier, ordinal)` fallback matching for reboots or restarted apps.
    private static func matchByBundleOrdinal(
        snapshot: WMSessionSnapshot,
        liveWindows: [SessionLiveWindow],
        isSameBoot: Bool,
        into matching: inout WindowMatching
    ) {
        let savedGroups = indexSavedByBundle(snapshot.windows, matching: matching)
        let liveGroups = indexLiveByBundle(liveWindows, matching: matching)

        for bundleKey in savedGroups.unmatched.keys.sorted() {
            guard let unmatchedSaved = savedGroups.unmatched[bundleKey],
                  let unmatchedLive = liveGroups.unmatched[bundleKey]
            else { continue }

            let (eligibleSaved, eligibleLive) = eligibleFallbackCandidates(
                unmatchedSaved: unmatchedSaved,
                unmatchedLive: unmatchedLive,
                savedPIDs: savedGroups.allPIDs[bundleKey] ?? [],
                livePIDs: liveGroups.allPIDs[bundleKey] ?? [],
                isSameBoot: isSameBoot
            )

            let orderedSaved = eligibleSaved.sorted { ($0.ordinal, $0.windowID) < ($1.ordinal, $1.windowID) }
            for (saved, live) in zip(orderedSaved, eligibleLive) {
                matching.liveBySavedID[saved.id] = live
                matching.recordByLiveID[live.id] = saved
            }
        }
    }

    /// Collects `allPIDs` across already-matched windows too so same-boot fallback matching can tell
    /// whether a saved window's owning process is still running.
    private static func indexSavedByBundle(
        _ savedWindows: [WMSessionSnapshot.WindowRecord],
        matching: WindowMatching
    ) -> (unmatched: [String: [WMSessionSnapshot.WindowRecord]], allPIDs: [String: Set<Int32>]) {
        var unmatched: [String: [WMSessionSnapshot.WindowRecord]] = [:]
        var allPIDs: [String: Set<Int32>] = [:]
        for saved in savedWindows {
            guard let bundle = saved.bundleIdentifier else { continue }
            let key = bundle.asciiLowercased
            allPIDs[key, default: []].insert(saved.processID)
            if matching.liveBySavedID[saved.id] == nil {
                unmatched[key, default: []].append(saved)
            }
        }
        return (unmatched, allPIDs)
    }

    /// Collects `allPIDs` across already-matched live windows too so newly opened windows in an
    /// existing process cannot steal a closed sibling's slot on the same boot.
    private static func indexLiveByBundle(
        _ liveWindows: [SessionLiveWindow],
        matching: WindowMatching
    ) -> (unmatched: [String: [SessionLiveWindow]], allPIDs: [String: Set<Int32>]) {
        var unmatched: [String: [SessionLiveWindow]] = [:]
        var allPIDs: [String: Set<Int32>] = [:]
        for live in liveWindows {
            guard let bundle = live.bundleIdentifier, SessionValidation.isValidBundleIdentifier(bundle) else { continue }
            let key = bundle.asciiLowercased
            allPIDs[key, default: []].insert(live.processID)
            if matching.recordByLiveID[live.id] == nil {
                unmatched[key, default: []].append(live)
            }
        }
        return (unmatched, allPIDs)
    }

    /// On the same boot, restricts fallback matching to processes that exited and relaunched under
    /// a new PID so a newly opened window in an existing process never steals a closed sibling's slot.
    private static func eligibleFallbackCandidates(
        unmatchedSaved: [WMSessionSnapshot.WindowRecord],
        unmatchedLive: [SessionLiveWindow],
        savedPIDs: Set<Int32>,
        livePIDs: Set<Int32>,
        isSameBoot: Bool
    ) -> (saved: [WMSessionSnapshot.WindowRecord], live: [SessionLiveWindow]) {
        guard isSameBoot else {
            return (unmatchedSaved, unmatchedLive)
        }
        return (
            unmatchedSaved.filter { !livePIDs.contains($0.processID) },
            unmatchedLive.filter { !savedPIDs.contains($0.processID) }
        )
    }

    /// Treats an absent bundle ID as compatible so transient AX failures do not break exact
    /// same-boot `(windowID, processID)` matches, while rejecting conflicting known bundles.
    static func bundlesCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return true }
        return lhs.asciiLowercased == rhs.asciiLowercased
    }
}
