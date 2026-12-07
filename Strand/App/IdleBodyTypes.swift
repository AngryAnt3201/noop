import Foundation
import SwiftUI
import Combine
import WhoopStore
import StrandAnalytics
import StrandDesign
import UniformTypeIdentifiers

// Idle Life: the few non-view types the engine uses that NOOP declares inside its screen files.

/// One resolved metric row for the fused record — the engine's `FusedMetricPoint` plus the display
/// label + unit this screen needs to render it. The Wave 3 Repository adapter builds these from the
/// rows it already loads (it owns the metric→label/unit mapping there, or reuses this one).
public struct FusedRow: Identifiable, Equatable {
    public let point: FusedMetricPoint
    /// Human label for the metric ("Resting HR", "Steps", "Sleep").
    public let label: String
    /// Optional accent colour world for the row's value (per-metric tint), defaulted to primary text.
    public let accentHex: String?

    public var id: String { point.metric }

    public init(point: FusedMetricPoint, label: String, accentHex: String? = nil) {
        self.point = point
        self.label = label
        self.accentHex = accentHex
    }
}

/// The whole fused day-record this screen renders. Built by the Wave 3 Repository adapter; passed in
/// via init so the view stays pure and previewable.
public struct FusedRecord: Equatable {
    /// The resolved rows, in display order (importance-first, per the hub rule).
    public let rows: [FusedRow]
    /// The device that OWNS the day's scores (from `DayOwnerResolver`) — shown as the day badge so the
    /// scores' single-owner invariant stays honest. Nil when no scored owner exists yet.
    public let dayOwner: FusionSource?
    /// How many distinct sources contributed across the whole record. Drives the single-source
    /// degradation: when ≤ 1 the screen shows a plain record with no provenance noise.
    public let contributingSourceCount: Int

    public init(rows: [FusedRow], dayOwner: FusionSource?, contributingSourceCount: Int) {
        self.rows = rows
        self.dayOwner = dayOwner
        self.contributingSourceCount = contributingSourceCount
    }
}

/// The single observable the L3 hook posts to and the card observes. Self-contained — the central wiring
/// (Wave 3) holds one instance and calls `present()` when `StressOnsetDetector.evaluate` returns
/// `shouldNudge`; the card binds to `pending`. Keeping it here (not in AppModel) means the UI lane owns
/// the whole surface; Wave 3 only needs to inject the instance + call `present`.
@MainActor
final class StressNudgeCenter: ObservableObject {
    /// A live nudge awaiting the user, or nil. Carries the engine's honest numbers for the card copy.
    @Published var pending: Nudge? = nil

    struct Nudge: Equatable {
        /// The fast short-window RMSSD at the moment of the dip (ms), for the honest sub-line.
        let fastRMSSD: Double?
        /// The slow baseline RMSSD (ms) it dipped below.
        let baselineRMSSD: Double?
        /// When it fired.
        let firedAt: Date
    }

    /// Post a nudge (the central L3 hook calls this on a fire). Idempotent-ish: a newer fire replaces an
    /// un-acted one.
    func present(fastRMSSD: Double?, baselineRMSSD: Double?) {
        pending = Nudge(fastRMSSD: fastRMSSD, baselineRMSSD: baselineRMSSD, firedAt: Date())
    }

    func dismiss() { pending = nil }
}

/// #849: an in-memory snapshot of everything `loadHistoryWide()` computes: the ~40 history-wide reads +
/// the per-workout strap-HR derivation. Held on the long-lived `Repository` (NOT TodayView's `@State`),
/// keyed by the `refreshSeq` it was built at, so a Today RE-MOUNT (TabView/module switch, or an
/// Apple-Health import that recreates the view, both tear down `@State`) can RESTORE these values without
/// re-running the heavy query pass. Restoring is a handful of in-memory assignments; the old code instead
/// re-ran the full history-wide reload on every re-mount, which is the lag #849 reports returning to Today
/// after an import. Built only after a real `loadHistoryWide()`; consumed when the seq still matches.
struct TodayHistoryWideCache {
    let sparks: [String: [Double]]
    let stepsEstByDay: [String: Int]
    let workouts: [WorkoutRow]
    let appleDays: [AppleDaily]
    let xiaomiDays: Int
    let xiaomiSleeps: Int
    let stressToday: Double?
    let fitnessAgeToday: Double?
    let vo2maxToday: Double?
    let vitalityToday: Double?
    // Hydration total/goal intentionally absent (#989): mutations don't bump refreshSeq, so a cached
    // value could restore stale. TodayView re-reads hydration live on restore instead.
}

/// #849/#932: an in-memory snapshot of everything `loadDayScoped()` computes for ONE viewed day: the Rest
/// score + its tile spark, the provenance winners, the selected day's 5-minute HR buckets, the day's step
/// activity class, the live Effort, the pinned chart axis and the overlapping sleep band. Held on the
/// long-lived `Repository` (NOT TodayView's `@State`), keyed by the (`refreshSeq`, viewed-day key) it was
/// built at, so a Today RE-MOUNT with unchanged data (macOS cold-mounts the screen on every sidebar switch)
/// can RESTORE these values without re-running the heavy `hrBuckets`/`hrSamples` reads, 170k+ HR rows/day
/// on a big library, the measured #932 frame degradation. The day key half of the pair is what makes day
/// navigation safe: another day's snapshot can never be served because its key differs. Built only after a
/// real `loadDayScoped()`; consumed when BOTH the seq AND the day key still match (see
/// `Repository.todayDayScopedLoadedSeq` / `todayDayScopedLoadedDayKey`).
struct TodayDayScopedCache {
    let restSpark: [Double]
    let restScore: Double?
    let provenanceByMetric: [String: String]
    let providerByMetric: [String: ScoreInputProvider]
    let hrPoints: [TrendPoint]
    let stepActivityClassToday: Int?
    let liveTodayStrain: Double?
    let hrAxis: ClosedRange<Date>
    let sleepToday: CachedSleepSession?
    /// When the snapshot was banked. TODAY hits are age-gated on this (`todayCacheMaxAge`): live banking
    /// does not bump `refreshSeq`, so an unbounded today snapshot would drift behind the 1Hz stream.
    let bankedAt: Date
}

/// #833 (Insights freeze): the snapshot InsightsView.load() builds, parked on the long-lived Repository so a
/// re-mount (macOS keys the NavigationSplitView detail with `.id`, so every sidebar switch cold-mounts the
/// screen) can RESTORE it in-memory instead of re-running the full history read on the @MainActor. The exact
/// twin of Today's `TodayHistoryWideCache` for #849; holds load()'s six computed outputs. Consumed only when
/// the seq AND the dayKey still match (see `Repository.insightsLoadedSeq` / `insightsLoadedDayKey`).
struct InsightsLoadCache {
    let behaviours: [String: Set<String>]
    /// Per behaviour, the days it was logged NO. Cached alongside `behaviours` because a restore that
    /// dropped it would leave the ranker with no controls and silently produce no insights at all.
    let controls: [String: Set<String>]
    let importedQuestions: [String]
    let dayAnswers: [String: Bool]
    /// The journal day offset the `dayAnswers` were read for (0 = today, 1 = yesterday, -1 = tomorrow). The
    /// restore guards on it so a re-mount, which resets `journalDayOffset` to 0, only reuses the cache when
    /// the cached answers match that reset day, otherwise it falls through to a fresh read (#833).
    let journalDayOffset: Int
    let outcomeByKey: [String: [String: Double]]
    let seriesByKey: [String: [(day: String, value: Double)]]
    let activityCosts: [ActivityCost]
    /// #322: per-question numeric journal series (question → [day: value]) for numeric journal items
    /// (e.g. "caffeine mg", "alcohol units"). A numeric series feeds the same effect ranker the metric
    /// outcomes do, so a numeric behaviour can rank in Insights. Empty for a yes/no-only journal.
    let numericJournalByKey: [String: [String: Double]]
}

/// #833/v7.7.2 (Apple Health per-source freeze): the snapshot AppleHealthView.load() builds, parked on the
/// long-lived Repository so a re-mount (macOS keys the NavigationSplitView detail with `.id`, so every sidebar
/// switch cold-mounts the screen) can RESTORE it in-memory instead of re-running the whole apple-health history
/// read on the @MainActor. The exact twin of `InsightsLoadCache` for #833; holds load()'s three `@State`
/// outputs. Consumed only when the seq AND the dayKey still match (see `Repository.appleHealthLoadedSeq` /
/// `appleHealthLoadedDayKey`).
struct AppleHealthLoadCache {
    let appleRows: [AppleDaily]
    let workoutCount: Int
    let series: [String: [(day: String, value: Double)]]
}

enum AvatarImage {
    /// Downscale `data` so its longest side is at most `maxDimension` points and re-encode as JPEG.
    /// Returns nil if the bytes can't be decoded (caller may fall back to the raw bytes).
    /// - `maxDimension`: the cap on the longest edge (default 256 — plenty for a circle-cropped avatar).
    /// - `quality`: JPEG quality 0...1.
    static func downscaledJPEG(from data: Data, maxDimension: CGFloat = 256, quality: CGFloat = 0.8) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // honour EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension),
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let out = NSMutableData()
        let type = UTType.jpeg.identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

enum CoupledView {
    /// The pure recovery→optimal-strain band. Returns nil when recovery is unknown. Bands per the doc above.
    static func optimalStrainRange(recovery: Double?) -> ClosedRange<Int>? {
        guard let r = recovery else { return nil }
        switch r {
        case 67...:   return 14...18
        case 34..<67: return 10...14
        default:      return 4...10
        }
    }
}
