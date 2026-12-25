import Foundation
import GRDB

/// Called inside the recording deletion transaction. The old cards and words must still
/// exist here: they are our evidence for what a telling contributed to a merged memory.
enum RecordingReconciliation {
    static func removeTellings(of id: SessionID, in db: Database) throws {
        let leaving = Set(try String.fetchAll(db, sql: "SELECT id FROM segment WHERE session_id = ?", arguments: [id.rawValue]))
        guard !leaving.isEmpty else { return }
        let touched = try Memory.fetchAll(db, sql: """
            SELECT * FROM memory WHERE id IN (
                SELECT memory_id FROM memory_span JOIN segment ON segment.id = memory_span.segment_id
                WHERE segment.session_id = ?
            ) OR created_from_candidate_id IN (
                SELECT candidate.id FROM candidate JOIN segment ON segment.id = candidate.segment_id
                WHERE segment.session_id = ?
            )
            """, arguments: [id.rawValue, id.rawValue])

        var removedNames = Set<String>()
        var removedHints: [String: Set<String>] = [:]
        var borrowed = Set<String>()
        let dateDependencies = try dependents(of: touched, in: db)
        for memory in touched {
            let key = memory.id.rawValue
            // SET NULL would leave the question's text behind, even when the memory goes.
            try db.execute(sql: "DELETE FROM curiosity_item WHERE source_memory_id = ? OR target_memory_id = ?", arguments: [key, key])
            let spans = try MemorySpan.filter(Column("memory_id") == key).order(Column("order")).fetchAll(db)
            let survivors = spans.filter { !leaving.contains($0.segmentID.rawValue) }
            let cards = try cards(of: memory, spans: spans, in: db)
            let removed = cards.filter { leaving.contains($0.segmentID.rawValue) }.compactMap(CandidatePayload.memory)
            removedNames.formUnion(removed.flatMap(\.allEntityRefs).map { MatchKey.of($0.text) })
            let titles = removed.compactMap(\.storyTitleHint).map(CandidateActions.storyTitle)
            if !titles.isEmpty, let story = try String.fetchOne(db, sql: "SELECT story_id FROM story_moment WHERE memory_id = ?", arguments: [key]) {
                removedHints[story, default: []].formUnion(titles)
            }
            guard let first = survivors.first else {
                try eraseMemory(key, in: db)
                continue
            }

            let retainedSegments = Set(survivors.map(\.segmentID))
            let kept = cards.filter { retainedSegments.contains($0.segmentID) }.compactMap(CandidatePayload.memory)
            let primary = try rewriteSpans(survivors, of: memory, cards: cards, in: db)
            var updated = memory
            let promoted = first.order != 0 || primary?.id != memory.createdFromCandidateID
            if promoted {
                let old = cards.first { $0.id == memory.createdFromCandidateID }.flatMap(CandidatePayload.memory)
                let new = primary.flatMap(CandidatePayload.memory)
                let quote = try new?.quote ?? words(of: first, in: db)
                // A folded memory may have carried its owner's rename in title_text.
                // Keep a rename of the target in preference to any generated heading.
                if old == nil || old?.title == memory.title || MemoryLabel.storedTitle(quote: memory.summaryQuote) == memory.title
                    || spans.first?.titleText == memory.title {
                    let generated = new.map { ($0.kind ?? .event).isMoment ? $0.title : MemoryLabel.storedTitle(quote: $0.quote) }
                    let title = primary == nil && first.candidateID != nil ? nil : first.titleText
                    updated.title = title ?? generated ?? MemoryLabel.storedTitle(quote: quote)
                }
                updated.summaryQuote = quote
                updated.createdFromCandidateID = primary?.id
                if try Bool.fetchOne(db, sql: """
                    SELECT hidden_from_timeline FROM session JOIN segment ON segment.session_id = session.id
                    WHERE segment.id = ?
                    """, arguments: [first.segmentID.rawValue]) == true {
                    updated.hiddenFromTimeline = true
                }
                if let old, memory.kind == (old.kind ?? .event) { updated.kind = new?.kind ?? .event }
                if primary == nil {
                    // No card to promote. Retain the timed words and original recording,
                    // with the missing primary ID as a repair signal. Never invent a card.
                    updated.excludedFromAI = true
                }
            }
            try pruneAnchors(of: &updated, keeping: kept, borrowed: &borrowed, in: db)
            try updated.update(db)
            try pruneLinks(of: key, keeping: kept, removing: removed, promoted: promoted, in: db)
            // Backfill can only embed the surviving text. An old comparison awaiting
            // review also depended on those words. Preserve decisions already made.
            try db.execute(sql: "DELETE FROM memory_embedding WHERE memory_id = ?", arguments: [key])
            try db.execute(sql: "DELETE FROM duplicate_pair WHERE status = 'open' AND (a_memory_id = ? OR b_memory_id = ?)", arguments: [key, key])
        }
        try removeUnusedStandIns(borrowed, in: db)
        try reconcileStories(removing: removedHints, in: db)
        try reconcileEntities(of: id, names: removedNames, in: db)
        if !touched.isEmpty { try resolve(dateDependencies, in: db) }
    }

    /// The original span usually has no candidate_id. Its card is stored on the memory.
    /// A continuation's payload is stored separately under the first card's rejection key.
    private static func cards(of memory: Memory, spans: [MemorySpan], in db: Database) throws -> [Candidate] {
        var ids = Set(spans.compactMap(\.candidateID))
        if let original = memory.createdFromCandidateID { ids.insert(original) }
        let segments = Set(spans.map(\.segmentID))
        var result: [Candidate] = []
        for id in ids {
            guard let card = try Candidate.fetchOne(db, key: id.rawValue), card.kind == .memory else { continue }
            result.append(card)
            let extras = try Candidate.filter(Column("rejection") == CandidateRepository.continuesReason(id)).fetchAll(db)
            result += extras.filter { segments.contains($0.segmentID) }
        }
        return result
    }

    /// Replace this memory's span rows as a unit. Their composite keys are the positions,
    /// and a segment index or timestamp is meaningful only within its own recording.
    private static func rewriteSpans(_ spans: [MemorySpan], of memory: Memory, cards: [Candidate], in db: Database) throws -> Candidate? {
        let orders = Dictionary(uniqueKeysWithValues: spans.enumerated().map { ($1.order, $0) })
        try db.execute(sql: "DELETE FROM memory_span WHERE memory_id = ?", arguments: [memory.id.rawValue])
        var primary: Candidate?
        for (i, var span) in spans.enumerated() {
            let id = span.candidateID ?? (span.order == 0 ? memory.createdFromCandidateID : nil)
            let card = cards.first { $0.id == id && $0.segmentID == span.segmentID }
            if i == 0 { primary = card }
            if span.candidateID != nil && card == nil {
                span.candidateID = nil
                span.titleText = nil
            }
            span.order = i
            span.continuesOrder = span.continuesOrder.flatMap { orders[$0] }
            try span.insert(db)
        }
        return primary
    }

    private static func words(of span: MemorySpan, in db: Database) throws -> String {
        try String.fetchAll(db, sql: """
            SELECT text FROM word WHERE segment_id = ? AND start_ms < ? AND end_ms > ? ORDER BY "index"
            """, arguments: [span.segmentID.rawValue, span.endMs, span.startMs]).joined(separator: " ")
    }

    private static func eraseMemory(_ id: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM domain_tag WHERE element_kind = 'memory' AND element_id = ?", arguments: [id])
        try db.execute(sql: "UPDATE anchor SET target_id = NULL, target_kind = 'none', resolved = 0 WHERE target_kind = 'memory' AND target_id = ?", arguments: [id])
        _ = try Memory.deleteOne(db, key: id)
    }

    private static func pruneAnchors(of memory: inout Memory, keeping kept: [MemoryOut], borrowed: inout Set<String>, in db: Database) throws {
        let anchors = try Anchor.filter(Column("memory_id") == memory.id.rawValue).fetchAll(db)
        let evidence = memory.range.evidenceText
        // The resolver also labels spoken absolute dates as stated. A date entered
        // separately, a confirmation and a chosen photo date belong to the owner.
        if !memory.range.isSettled || (memory.range.origin == .stated && anchors.contains { $0.phrase == evidence }) {
            memory.range = .unplaced
        }
        var supported = kept.flatMap(\.anchors)
        for anchor in anchors {
            if let index = supported.firstIndex(where: {
                $0.phrase == anchor.phrase && $0.relation == anchor.relation && $0.targetText == anchor.targetText && $0.value == anchor.value
            }) {
                supported.remove(at: index)
            } else {
                if anchor.targetKind == .memory, let id = anchor.targetID { borrowed.insert(id) }
                _ = try Anchor.deleteOne(db, key: anchor.id.rawValue)
            }
        }
    }

    /// A merge unions links. Intersect those existing links with surviving evidence,
    /// without creating a link the owner may have explicitly removed after the merge.
    private static func pruneLinks(of key: String, keeping kept: [MemoryOut], removing removed: [MemoryOut],
                                   promoted: Bool, in db: Database) throws {
        let owner = try String.fetchOne(db, sql: "SELECT entity_id FROM person WHERE is_owner = 1")
        for link in try MomentEntity.filter(Column("memory_id") == key).fetchAll(db) {
            let id = link.entityID.rawValue
            guard let entity = try Entity.fetchOne(db, key: id) else { continue }
            func supports(_ output: MemoryOut) -> Bool {
                if link.relation == .detail && (output.aboutRef == id || output.aboutRef == "self" && id == owner) { return true }
                if entity.type == .person {
                    let name = SaidName.key(link.roleText ?? entity.title)
                    return output.peopleRefs.contains { SaidName.key($0) == name }
                        || output.handlePeople.contains { SaidName.key($0.saidName) == name }
                }
                return output.allEntityRefs.contains { ref in
                    ref.likelyEntityID == id || (ref.kind.entityType == entity.type && MatchKey.of(ref.text) == MatchKey.of(entity.title))
                }
            }
            let survives = kept.contains(where: supports)
            let wasSpoken = removed.contains(where: supports)
            let inferred = link.origin != nil && link.origin != .confirmed
            if !survives && link.origin != .confirmed && (wasSpoken || inferred) {
                _ = try link.delete(db)
            } else {
                // A confirmation keeps the relationship, not words supported solely by
                // the departing telling. Handles are scoped to the primary recording.
                var remaining = link
                if !survives && wasSpoken { remaining.roleText = nil }
                if promoted || !survives && wasSpoken { remaining.personHandle = nil }
                if remaining != link { try remaining.update(db) }
            }
        }
    }

    /// A stand-in can have borrowed the *first* span when a later telling named it.
    private static func removeUnusedStandIns(_ ids: Set<String>, in db: Database) throws {
        for id in ids {
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM memory m WHERE m.id = ? AND m.created_from_candidate_id IS NULL
                    AND m.summary_quote = m.title AND m.origin IS NULL AND m.chapter_id IS NULL
                    AND m.hidden_from_timeline = 0 AND m.excluded_from_ai = 0
                    AND NOT EXISTS (SELECT 1 FROM anchor WHERE target_id = m.id OR memory_id = m.id)
                    AND NOT EXISTS (SELECT 1 FROM story_moment WHERE memory_id = m.id)
                    AND NOT EXISTS (SELECT 1 FROM collection_memory WHERE memory_id = m.id)
                    AND NOT EXISTS (SELECT 1 FROM moment_entity WHERE memory_id = m.id)
                    AND NOT EXISTS (SELECT 1 FROM domain_tag WHERE element_kind = 'memory' AND element_id = m.id)
                    AND NOT EXISTS (SELECT 1 FROM photo_link WHERE memory_id = m.id))
                """, arguments: [id]) == true else { continue }
            try db.execute(sql: "DELETE FROM curiosity_item WHERE source_memory_id = ? OR target_memory_id = ?", arguments: [id, id])
            try eraseMemory(id, in: db)
        }
    }

    /// Stories have no title provenance. Only clear an exact match for a departing
    /// hint, and only when none of the remaining members supplied that same hint.
    private static func reconcileStories(removing removed: [String: Set<String>], in db: Database) throws {
        for (id, hints) in removed {
            guard let title = try Story.fetchOne(db, key: id)?.title, hints.contains(title) else { continue }
            let cards = try Candidate.fetchAll(db, sql: """
                SELECT c.* FROM story_moment sm JOIN memory m ON m.id = sm.memory_id
                JOIN memory_span ms ON ms.memory_id = m.id
                JOIN candidate c ON c.id = coalesce(ms.candidate_id, m.created_from_candidate_id)
                WHERE sm.story_id = ?
                """, arguments: [id])
            if !cards.compactMap(CandidatePayload.memory).compactMap(\.storyTitleHint).map(CandidateActions.storyTitle).contains(title) {
                try db.execute(sql: "UPDATE story SET title = NULL WHERE id = ?", arguments: [id])
            }
        }
    }

    /// Entity spans are pointers to audio. Replace a lost pointer only from another
    /// link. Remove an unheld guess only if the recording supplied its name.
    private static func reconcileEntities(of id: SessionID, names: Set<String>, in db: Database) throws {
        let affected = try Entity.fetchAll(db, sql: """
            SELECT * FROM entity WHERE id IN (
                SELECT entity_id FROM entity_span es JOIN segment s ON es.segment_id = s.id WHERE s.session_id = ?
            ) OR created_from_candidate_id IN (
                SELECT c.id FROM candidate c JOIN segment s ON c.segment_id = s.id WHERE s.session_id = ?
            )
            """, arguments: [id.rawValue, id.rawValue])
        try db.execute(sql: "DELETE FROM entity_span WHERE segment_id IN (SELECT id FROM segment WHERE session_id = ?)", arguments: [id.rawValue])
        for entity in affected {
            let key = entity.id.rawValue
            try db.execute(sql: """
                INSERT OR IGNORE INTO entity_span (entity_id, segment_id, start_ms, end_ms, "order")
                SELECT me.entity_id, ms.segment_id, ms.start_ms, ms.end_ms, 0
                FROM moment_entity me JOIN memory_span ms ON ms.memory_id = me.memory_id
                JOIN memory m ON m.id = me.memory_id
                WHERE me.entity_id = ? AND ms."order" = 0 ORDER BY m.created_at, m.id LIMIT 1
                """, arguments: [key])
            guard entity.range == .unplaced, entity.detailText == nil, !entity.hiddenFromTimeline, !entity.excludedFromAI else { continue }
            if entity.type == .person {
                guard let person = try Person.fetchOne(db, sql: Person.selectSQL + "WHERE person.entity_id = ?", arguments: [key]),
                      person.createdByGuess, !person.isOwner, person.nameOrigin == .said, person.contactIdentifier == nil,
                      person.contactPhotoID == nil, person.notes == nil, person.birthDate == nil else { continue }
            } else {
                let source = try entity.createdFromCandidateID.flatMap { try Candidate.fetchOne(db, key: $0.rawValue) }.flatMap(CandidatePayload.mention)
                guard names.contains(MatchKey.of(entity.title)) || entity.title == source?.text || entity.title == source?.title else { continue }
            }
            try db.execute(sql: """
                DELETE FROM entity WHERE id = :key
                  AND NOT EXISTS (SELECT 1 FROM candidate c JOIN segment s ON s.id = c.segment_id
                                  WHERE c.id = entity.created_from_candidate_id AND s.session_id != :session)
                  AND NOT EXISTS (SELECT 1 FROM moment_entity WHERE entity_id = :key)
                  AND NOT EXISTS (SELECT 1 FROM entity_span WHERE entity_id = :key)
                  AND NOT EXISTS (SELECT 1 FROM session WHERE subject_entity_id = :key AND id != :session)
                  AND NOT EXISTS (SELECT 1 FROM photo_link WHERE entity_id = :key)
                  AND NOT EXISTS (SELECT 1 FROM photo_page_declined WHERE entity_id = :key)
                  AND NOT EXISTS (SELECT 1 FROM domain_tag WHERE element_kind = 'entity' AND element_id = :key)
                  AND NOT EXISTS (SELECT 1 FROM contact_declined WHERE person_id = :key)
                  AND NOT EXISTS (SELECT 1 FROM mention m JOIN segment s ON m.segment_id = s.id
                                  WHERE person_id = :key AND s.session_id != :session)
                  AND NOT EXISTS (SELECT 1 FROM candidate_person_choice pc JOIN candidate c ON pc.candidate_id = c.id
                                  JOIN segment s ON c.segment_id = s.id WHERE person_id = :key AND s.session_id != :session)
                """, arguments: ["key": key, "session": id.rawValue])
        }
    }

    /// Follow date dependencies before removing a target severs these edges. An
    /// unrelated recording's own inferred dates must not change during deletion.
    private static func dependents(of memories: [Memory], in db: Database) throws -> Set<MemoryID> {
        var affected = Set(memories.map(\.id))
        guard !affected.isEmpty else { return affected }
        let references = try Anchor.filter(Column("target_kind") == AnchorTargetKind.memory.rawValue).fetchAll(db)
        let edges = Dictionary(grouping: references, by: \.targetID)
        var queue = Array(affected)
        while let id = queue.popLast() {
            for link in edges[id.rawValue, default: []] where affected.insert(link.memoryID).inserted {
                queue.append(link.memoryID)
            }
        }
        return affected
    }

    /// Run the pure resolver on the new state without starting another transaction.
    private static func resolve(_ touched: Set<MemoryID>, in db: Database) throws {
        let memories = try Memory.order(Column("created_at")).fetchAll(db)
        let spans = try MemorySpan.filter(Column("order") == 0).fetchAll(db)
        let primary = Dictionary(uniqueKeysWithValues: spans.map { ($0.memoryID, $0) })
        let refs = memories.compactMap { memory -> MemoryRef? in
            guard let first = primary[memory.id] else { return nil }
            return MemoryRef(id: memory.id, title: memory.title, range: memory.range,
                             primarySpan: .init(segmentID: first.segmentID, startMs: first.startMs, endMs: first.endMs), kind: memory.kind)
        }
        let anchors = try Anchor.order(Column.rowID).fetchAll(db)
        let date = try Date.fetchOne(db, sql: "SELECT coalesce((SELECT birth_date FROM profile WHERE id = 1), (SELECT birth_date FROM person WHERE is_owner = 1))")
        let chapters = try Chapter.fetchAll(db).map { chapter in
            var result = chapter
            result.range = chapter.anchorRange(members: memories.filter { $0.chapterID == chapter.id && $0.isMoment && $0.range.isSettled }.map(\.range))
            return result
        }
        let input = ResolverInput(memories: refs, anchors: anchors, birthDate: date.map { CivilDate.today(now: $0) }, chapters: chapters)
        let output = Resolver.resolve(input)
        for var memory in memories where touched.contains(memory.id) {
            guard let range = output.placements[memory.id] else { continue }
            memory.range = range
            try memory.update(db)
        }
        let settled = Set(memories.filter(\.range.isSettled).map(\.id))
        for var anchor in anchors where touched.contains(anchor.memoryID) && !settled.contains(anchor.memoryID) {
            anchor.resolved = output.resolvedAnchorIDs.contains(anchor.id)
            try anchor.update(db)
        }
        for id in touched {
            try db.execute(sql: """
                DELETE FROM curiosity_item WHERE kind = 'unresolved_anchor' AND status = 'open'
                AND (source_memory_id = ? OR target_memory_id = ?)
                """, arguments: [id.rawValue, id.rawValue])
        }
        for draft in output.curiosity where draft.sourceMemoryID.map(touched.contains) == true || draft.targetMemoryID.map(touched.contains) == true {
            let item = CuriosityItem(id: .init(), kind: draft.kind, text: draft.text, payoffCount: draft.payoffCount,
                                     status: .open, sourceMemoryID: draft.sourceMemoryID, targetMemoryID: draft.targetMemoryID)
            try item.insert(db)
        }
    }
}
