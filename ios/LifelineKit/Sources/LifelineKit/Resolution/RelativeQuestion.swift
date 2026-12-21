import Foundation

/// Keep both sides of the comparison as shown. A tap must still match them at write time.
public struct RelativeQuestion: Equatable, Sendable {
    public struct Choice: Equatable, Identifiable, Sendable {
        public var id: String
        public var label: String
        public var resultingRange: TimeRange
        /// The sentence stored as the range's evidence ("before Graduation (2004)").
        public var evidence: String
    }

    let memory: MemoryRef
    let comparison: MemoryRef
    let anchor: Anchor?
    public var memoryID: MemoryID { memory.id }
    public let prompt: String
    public let choices: [Choice]
    /// The anchor this question settles, when it came from one.
    public var anchorID: AnchorID? { anchor?.id }
}

public enum RelativeQuestions {
    /// The one question a memory admits, or nil. Order of preference:
    /// (a) an unresolved relative anchor whose target is placed: before or after it;
    /// (b) a multi-year guess with a known year inside the band: before, in or after that year;
    /// nothing else. A birthday alone would make a date question and is not used.
    public static func question(for memory: MemoryRef, anchors: [Anchor], placed: [MemoryRef], siblings: [MemoryRef],
                                birthDate: CivilDate?, config: ResolverConfig) -> RelativeQuestion? {
        guard !memory.range.isSettled, memory.kind.isMoment else { return nil }
        if let q = beforeOrAfter(memory, anchors: anchors, placed: placed, config: config) { return q }
        return compareYear(memory, siblings: siblings)
    }

    /// The choice's range as a confirmed range with the choice as its evidence.
    public static func apply(_ choice: RelativeQuestion.Choice, to memory: MemoryRef) -> TimeRange {
        var range = choice.resultingRange
        range.origin = .confirmed
        range.evidenceText = choice.evidence
        return range
    }

    // MARK: - (a)

    private static func beforeOrAfter(_ memory: MemoryRef, anchors: [Anchor], placed: [MemoryRef], config: ResolverConfig) -> RelativeQuestion? {
        for anchor in anchors where anchor.memoryID == memory.id && anchor.isRelative && !anchor.resolved {
            guard let target = target(of: anchor, in: placed), target.range.isPlaced else { continue }
            let year = yearLabel(target.range)
            let before = narrowed(memory.range, by: target.range.widened(by: config.relativeSlackYears, toward: .earlier).asGuess(anchor.phrase))
            let after = narrowed(memory.range, by: target.range.widened(by: config.relativeSlackYears, toward: .later).asGuess(anchor.phrase))
            guard let before, let after else { continue }
            return RelativeQuestion(
                memory: memory, comparison: target, anchor: anchor,
                prompt: "Was this before or after \(target.title)?",
                choices: [
                    .init(id: "before", label: "Before (\(year))", resultingRange: before, evidence: "before \(target.title) (\(year))"),
                    .init(id: "after", label: "After (\(year))", resultingRange: after, evidence: "after \(target.title) (\(year))"),
                ])
        }
        return nil
    }

    private static func target(of anchor: Anchor, in placed: [MemoryRef]) -> MemoryRef? {
        // An absent or hidden target must not silently become another memory with a similar name.
        if let id = anchor.targetID { return placed.first { $0.id.rawValue == id } }
        if let phrase = anchor.targetText { return placed.first { Resolver.matches($0.title, phrase) } }
        return nil
    }

    // MARK: - (b)

    private static func compareYear(_ memory: MemoryRef, siblings: [MemoryRef]) -> RelativeQuestion? {
        let band = memory.range
        guard band.origin == .inferred, let lo = band.earliest, let hi = band.latest, hi.year > lo.year else { return nil }
        guard let sibling = siblings.first(where: { s in
            guard s.id != memory.id, s.kind.isMoment, s.range.readsAsSaid || s.range.isFromPhoto,
                  let year = s.range.earliest?.year, year == s.range.latest?.year else { return false }
            return (lo.year...hi.year).contains(year)
        }), let year = sibling.range.earliest?.year else { return nil }

        // The person confirms only the relation. Never show the guessed far edge as a date they gave.
        var choices: [RelativeQuestion.Choice] = []
        if lo.year < year {
            let before = TimeRange.span(lo, .lastOfYear(year - 1), granularity: .year, origin: .inferred, evidence: nil)
            choices.append(.init(id: "before", label: "Before \(year)", resultingRange: before, evidence: "before \(year)"))
        }
        if let same = TimeRange.year(year, origin: .inferred, evidence: nil).intersect(band) {
            choices.append(.init(id: "in", label: "In \(year)", resultingRange: same, evidence: "in \(year)"))
        }
        if year < hi.year {
            let after = TimeRange.span(.firstOfYear(year + 1), hi, granularity: .year, origin: .inferred, evidence: nil)
            choices.append(.init(id: "after", label: "After \(year)", resultingRange: after, evidence: "after \(year)"))
        }
        return RelativeQuestion(
            memory: memory, comparison: sibling, anchor: nil,
            prompt: "When was this compared with “\(sibling.title)” in \(year)?", choices: choices)
    }

    // MARK: - Helpers

    /// The band restricted to what the memory already allows, when it is placed.
    private static func narrowed(_ own: TimeRange, by band: TimeRange) -> TimeRange? {
        guard own.isPlaced else { return band }
        guard var out = band.intersect(own) else { return nil }
        out.origin = .inferred
        return out
    }

    private static func yearLabel(_ range: TimeRange) -> String {
        guard let a = range.earliest?.year, let b = range.latest?.year else { return "" }
        return TimeRange.yearSpan(a, b)
    }
}

private extension TimeRange {
    func asGuess(_ evidence: String) -> TimeRange {
        var out = self
        out.likelyStart = nil; out.likelyEnd = nil
        out.granularity = .year
        out.origin = .inferred
        out.evidenceText = evidence
        return out
    }
}
