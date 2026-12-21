# App Search Ranking

SweetMX ranks typed application queries using a 4-tier text match hierarchy
combined with local-only, 30-day exponentially decaying pick frecency. Frequently
chosen apps rise above comparable matches within the same tier without allowing
weak fuzzy matches to beat exact or prefix hits.

## Match Hierarchy & Scoring

`FuzzyMatcher` assigns every candidate a coarse `MatchTier` and integer
relevance score, evaluating both `searchableName` (localized display name) and
`searchableFilename` (`.app` stem) and keeping whichever yields the higher
`(tier, score)` pair, while row highlights always come from the display name:

| Priority | `MatchTier` | Condition |
| --- | --- | --- |
| 1 | `exact` | Folded query matches the full candidate string |
| 2 | `prefixOrWordStart` | Contiguous substring starts at index `0` or right after `' '`, `'-'`, or `'_'` |
| 3 | `interiorSubstring` | Contiguous substring starts mid-word |
| 4 | `fuzzy` | Non-contiguous subsequence match |

Within `SearchService`, matching results sort deterministically by:

1. `tier` descending
2. `usageWeight` descending (quantized integer milli-weights from
   `AppRankingWeights`)
3. `score` descending
4. `ApplicationInfo.isOrderedBefore` (alphabetical / path tie-breaker)

Unfiltered empty queries keep the existing Most Recently Used order from
`RecentApplicationsStore` ahead of the alphabetical application list.

## 30-Day Frecency Model

`AppUsageSnapshot` (`Sources/SweetMX/Search/AppUsageSnapshot.swift`) stores
per-bundle records containing:

- `totalPicks`: non-decaying lifetime pick counter shown in inspector and
  detail views.
- `decayedWeight`: exponentially decaying float capped at `1,000,000.0`.
- `lastPickedAt`: timestamp of the most recent recorded launch.

On each pick at `now`:

```text
elapsed     = max(0, now - lastPickedAt)
weight_new  = weight_old * 2^(-elapsed / 30 days) + 1.0
```

- Clamping `elapsed >= 0` prevents backwards system-clock jumps from
  amplifying historical weights.
- `rankingWeights(at:)` quantizes `effectiveWeight(at:) * 1000` into an
  immutable `[String: Int]` `AppRankingWeights` snapshot delivered to
  `SearchService` under `lock` without invalidating the prefix-refinement
  candidate cache; `rankingExplanation(for:)` refreshes weights on demand so
  detail sheets always reflect the current clock.
- Opening **Applications** mode or **App Ranking…** refreshes weights against
  the current clock without writing to disk.

## Pick Recording vs. External Activations

Only intentional SweetMX launcher selections (`AppSearchModel.launch(bundlePath:)`
when switching to a running app via `onFocusRunningApp` or completing `open`
with `.opened`) record a pick in `AppUsageStore`. External activations via
`Cmd+Tab`, Spotlight, Dock, or Finder (`observeWorkspaceActivity`) update MRU
recents only and never increment search-ranking counts.

Turn on **Pause Tracking** (`AppRanking.trackingPaused`, mirrored to
`app-settings.json`) to stop recording new picks while preserving existing
weights until reset or decayed.

## Visibility & Controls

- **Menu Bar → App Ranking… (`AppRankingWindowController`):** Lazily
  constructs a resizable window hosting `AppRankingInspectorView` (filter by
  name/path, sort by **Effective Weight**, **Total Picks**, **Last Picked**, or
  **Name**, pause tracking toggle, normalized relative-strength meter, lifetime
  pick count, relative last-picked date, **Not Installed** badge, per-app
  **Reset**, **Clean Uninstalled**, and sheet-modal Cancel-default **Clear All…**).
- **Row Context Menu (`ResultsList`):**
  - **Ranking Details… (`AppRankingDetailSheet`):** Non-activating glass sheet
    explaining the clicked row's active-query **Match Tier**, **Match Score**,
    and **Result Rank** (`#k of N`) alongside **Lifetime Picks**,
    **Effective Weight**, and **Last Picked**, plus **Reset Ranking** and
    **Open Inspector…**.
  - **Reset Ranking:** Immediately removes stored history for that app when an
    entry exists.

## Storage, Pruning & Privacy

`AppUsageStore` persists solely through `WMPlatform.PrivateFileStore`:

- **Path:** `~/Library/Application Support/SweetMX/app_usage.json` (`0700` dir,
  `0600` file, `O_NOFOLLOW`, `st_nlink == 1`, `fsync`, atomic `renameat`).
- **Schema & bounds:** Version `1` JSON capped at `128 KiB` and `500` entries
  (weakest existing entries evicted whenever count or byte budget overflows,
  escaping `/` disabled). Keys must pass strict lexical `.app` path validation
  (`isValidBundlePath`), and timestamps are bounded to `1970-01-01`..`2100-01-01`
  UTC.
- **Zero query history:** Typed search queries are never persisted to disk.
- **Zero path logging:** `OSLog` errors under category `ranking` record only the
  operation name and state transition, never bundle paths, app names, or
  queries.
- **Fail-closed states:** Corrupt files (`corruptPreserved`) remain untouched on
  disk across startup, picks, per-app resets, pruning, and exit flushes until
  explicitly replaced by **Clear All…** (picks recorded while an explicit
  overwrite is finishing still flush safely). Unsafe paths (`refusedUnsafe`,
  e.g., symlinks, hardlinks, wrong owner, or loose modes) lock out disk reads,
  disk writes, and destructive inspector resets for the session.
- **Stale pruning:** Automatic pruning runs only when `ApplicationIndexer`
  finishes a complete non-truncated scan across all roots with zero enumeration
  errors and `persistenceState == .healthy`; **Clean Uninstalled** exposes
  manual pruning in the inspector.
- **Persistence cadence:** Picks coalesce for `5 s` on a serial utility queue;
  explicit resets, clears, and prunes dispatch immediately; normal quit and
  termination signals drain in-flight I/O and flush synchronously before exit.
