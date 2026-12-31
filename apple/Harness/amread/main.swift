import Foundation

// Standalone harness for SourceReadRules.swift (compiled with it; no app code, no xcodebuild).
// Run: swiftc -o amread-harness main.swift ~/forges/levi/pocketdj-wt-amread/apple/PocketDJ/Services/Collections/SourceReadRules.swift && ./amread-harness [seeds]

var failures = 0
var passes = 0
func check(_ cond: Bool, _ name: String) {
    if cond { passes += 1 } else { failures += 1; print("FAIL: \(name)") }
}

struct SetGate: SourceDuplicateGate {
    typealias Identity = String
    var seen = Set<String>()
    mutating func admit(_ identity: String) -> Bool { seen.insert(identity).inserted }
}

// Unit-test ids look like "a1", "a2": the first character is the recording. Sim ids look like "r3#2".
func firstCharIdentity(_ id: String) -> String? { id.first.map { String($0) } }
func simIdentity(_ id: String) -> String? { id.split(separator: "#").first.map { String($0) } }

func reconcileNew(_ members: [String], _ snapshot: [String], _ source: [String],
                  _ local: SourceLocalRecord?, day: String = "d1",
                  identity: (String) -> String? = firstCharIdentity) -> SourceReconcileOutcome {
    SourceReconciler.reconcile(members: members, snapshot: snapshot, source: source, local: local,
                               day: day, identity: identity, gate: SetGate())
}

// MARK: unit cases
// First run: no local record. Seeds `seen` from this read and removes nothing.
let first = reconcileNew(["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1"], ["a1", "b1"], nil)
check(first.removed.isEmpty && first.members == ["a1", "b1", "c1", "d1"], "first run removes nothing")
check(first.local.seen == ["a1", "b1"], "first run seeds seen from the read")

// A small removal applies at once when this device has seen the song.
let small = reconcileNew(["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1"], ["a1", "b1", "c1"],
                         SourceLocalRecord(seen: ["a1", "b1", "c1", "d1"], pending: nil))
check(small.removed == ["d1"] && small.members == ["a1", "b1", "c1"], "1 of 4 removed applies at once")
check(small.snapshot == ["a1", "b1", "c1"], "applied removal leaves the snapshot")
check(!small.local.seen.contains("d1"), "applied removal leaves the seen set")

// Mass removal is held, then applied on the third distinct day.
let seenAll = SourceLocalRecord(seen: ["a1", "b1", "c1", "d1"], pending: nil)
let h1 = reconcileNew([ "a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1"], [], seenAll, day: "d1")
check(h1.removed.isEmpty && h1.heldRemovals.count == 4, "all removed is held on day 1")
check(h1.snapshot == ["a1", "b1", "c1", "d1"], "held pass keeps the snapshot")
let h2 = reconcileNew(["a1", "b1", "c1", "d1"], h1.snapshot, [], h1.local, day: "d2")
check(h2.removed.isEmpty && h2.heldRemovals.count == 4, "held on day 2")
let h3 = reconcileNew(["a1", "b1", "c1", "d1"], h2.snapshot, [], h2.local, day: "d3")
check(h3.removed.count == 4 && h3.members.isEmpty && h3.local.pending == nil, "applied on the third distinct day")

// Id swap: same recording, one-to-one. Replaced in place; nothing removed or added.
let swap = reconcileNew(["a1", "b1"], ["a1", "b1"], ["a2", "b1"],
                        SourceLocalRecord(seen: ["a1", "b1"], pending: nil))
check(swap.members == ["a2", "b1"] && swap.replacements == ["a1": "a2"], "swap replaces in place")
check(swap.removed.isEmpty && swap.appended.isEmpty, "swap is not a removal plus an add")
check(swap.snapshot == ["a2", "b1"], "swap updates the snapshot")
check(swap.local.seen.contains("a2") && !swap.local.seen.contains("a1"), "swap updates the seen set")

// Swap where the listener had already deleted the old id: only the snapshot changes.
let swapDeleted = reconcileNew(["b1"], ["a1", "b1"], ["a2", "b1"],
                               SourceLocalRecord(seen: ["a1", "b1"], pending: nil))
check(swapDeleted.members == ["b1"] && swapDeleted.appended.isEmpty, "deleted-then-swapped adds nothing")
check(Set(swapDeleted.snapshot) == Set(["a1", "b1"]), "deleted-then-swapped records nothing new: the deleted recording does not return under a new id")

// Ambiguous: two old ids for one recording and one new id. Keep the old rows; not a removal.
let amb = reconcileNew(["a1", "a3"], ["a1", "a3"], ["a2"],
                       SourceLocalRecord(seen: ["a1", "a3"], pending: nil))
check(amb.removed.isEmpty && amb.members == ["a1", "a3"], "ambiguous swap keeps old rows")
check(amb.appended.isEmpty && amb.snapshot == ["a1", "a3"], "ambiguous swap adds nothing and records nothing")

// A duplicate the gate refuses is not recorded in the snapshot, so it can be tried again later.
let refused = reconcileNew(["x1"], ["x1"], ["x1", "x2"], SourceLocalRecord(seen: ["x1"], pending: nil))
check(refused.appended.isEmpty && refused.snapshot == ["x1"], "refused twin is not recorded as added")

// Add, then the source drops it, then the listener re-adds it by hand: removed once, then it stays.
let base = SourceLocalRecord(seen: ["a1", "b1", "c1", "d1"], pending: nil)
let add1 = reconcileNew(["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1", "e1"], base)
check(add1.appended == ["e1"] && add1.snapshot.contains("e1") && add1.local.seen.contains("e1"), "source add applies and is recorded")
let drop1 = reconcileNew(add1.members, add1.snapshot, ["a1", "b1", "c1", "d1"], add1.local)
check(drop1.removed == ["e1"] && !drop1.members.contains("e1") && !drop1.snapshot.contains("e1"), "dropped add is removed once")
let readd = reconcileNew(drop1.members + ["e1"], drop1.snapshot, ["a1", "b1", "c1", "d1"], drop1.local)
check(readd.removed.isEmpty && readd.members.contains("e1"), "listener re-add of a dropped song stays")

// Listener deletes a song the source added during a hold; the source still lists it: it is not re-added.
let deleted = reconcileNew(["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1", "e1"], ["a1", "b1", "c1", "d1", "e1"], base)
check(deleted.appended.isEmpty && !deleted.members.contains("e1"), "listener delete is not re-added")

// Second device lags: it has not seen a song the other device added. It must not remove it.
let lagging = reconcileNew(["a1", "b1", "c1", "d1", "e1"], ["a1", "b1", "c1", "d1", "e1"], ["a1", "b1", "c1", "d1"],
                           SourceLocalRecord(seen: ["a1", "b1", "c1", "d1"], pending: nil))
check(lagging.removed.isEmpty && lagging.members.contains("e1"), "lagging device does not remove unseen songs")

// Local file lost: a pass after that seeds and removes nothing, even for a large drop.
let lost = reconcileNew(["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1"], [], nil)
check(lost.removed.isEmpty && lost.members.count == 4, "lost local file removes nothing")

// Hold record keeps the adds out of the ratio (10 songs, 6 dropped, 5 added, twice).
let tenMembers = (0..<10).map { "s\($0)" }
let idOf: (String) -> String? = { _ in nil }
let ten = SourceLocalRecord(seen: tenMembers, pending: nil)
let src9 = ["s0", "s1", "s2", "s3", "n1", "n2", "n3", "n4", "n5"]
let p1 = reconcileNew(tenMembers, tenMembers, src9, ten, day: "d1", identity: idOf)
check(p1.heldRemovals.count == 6 && p1.removed.isEmpty, "10/6 is held on day 1")
check(p1.snapshot.count == 15 && p1.local.pending?.addedSongIds?.count == 5, "day 1 records the five adds")
let p2 = reconcileNew(p1.members, p1.snapshot, src9, p1.local, day: "d2", identity: idOf)
check(p2.heldRemovals.count == 6 && p2.removed.isEmpty, "10/6 still held on day 2 (adds do not dilute)")
let p3 = reconcileNew(p2.members, p2.snapshot, src9, p2.local, day: "d3", identity: idOf)
check(p3.removed.count == 6 && p3.local.pending == nil, "applies on day 3")

// Hold-only pass: nothing changes except the local record.
let hold = reconcileNew(["a1", "b1", "c1", "d1"], ["a1", "b1", "c1", "d1"], [],
                        SourceLocalRecord(seen: ["a1", "b1", "c1", "d1"], pending: nil))
check(!hold.membersChanged && !hold.snapshotChanged, "hold-only pass changes no rows and no snapshot")

// Hold message and decide still agree with the spec.
check(SourceRemovalGuard.holdMessage(heldCount: 1).hasPrefix("Kept 1 song "), "singular message")
check(SourceRemovalGuard.holdMessage(heldCount: 5).contains("3 different days"), "message states the window")

// Paging (the same helper the indexer and write-back use)
struct Batch { var items: [Int]; var more: Bool }
let b3: [Batch] = [Batch(items: [1,2], more: true), Batch(items: [3], more: true), Batch(items: [4], more: false)]
var idx = 0
let paged = await PagedRead.readAll(first: b3[0], items: { $0.items }, hasNext: { $0.more }, next: { _ -> Batch? in idx += 1; return b3[idx] })
check(paged == .success([1,2,3,4]), "every batch is loaded")
struct Boom: Error {}
check(await PagedRead.readAll(first: Batch(items: [1], more: true), items: { $0.items }, hasNext: { $0.more }, next: { _ -> Batch? in throw Boom() }) == .failure(.batchThrew(batch: 2)), "a throw fails the whole read")
check(await PagedRead.readAll(first: nil as Batch?, items: { $0.items }, hasNext: { $0.more }, next: { $0 }) == .failure(.firstMissing), "missing first batch fails")
check(await PagedRead.readAll(first: Batch(items: [1], more: true), items: { $0.items }, hasNext: { $0.more }, next: { _ -> Batch? in nil }) == .failure(.batchMissing(batch: 2)), "nil next while more is promised fails")
check(await PagedRead.readAll(first: Batch(items: [1], more: true), items: { $0.items }, hasNext: { $0.more }, next: { _ -> Batch? in Batch(items: [1], more: true) }) == .failure(.tooManyBatches), "runaway paging is capped")

// Failed reads keep the previous entry
struct Entry: Identifiable, Equatable { var id: String; var name: String; var readFailed: Bool? }
let prev = [Entry(id: "x", name: "old", readFailed: nil), Entry(id: "y", name: "gone", readFailed: nil)]
let incoming = [Entry(id: "x", name: "", readFailed: true), Entry(id: "y", name: "", readFailed: true), Entry(id: "z", name: "new", readFailed: nil), Entry(id: "e", name: "", readFailed: nil)]
let resolved = SourceReadRule.resolve(incoming: incoming, previous: prev, failed: { $0.readFailed == true })
check(resolved.first(where: { $0.id == "x" })?.name == "old" && resolved.first(where: { $0.id == "y" })?.name == "gone", "failed read keeps previous")
check(resolved.first(where: { $0.id == "e" }) != nil, "a truly empty but read playlist stays")
check(SourceReadRule.resolve(incoming: [Entry(id: "q", name: "", readFailed: true)], previous: [Entry](), failed: { $0.readFailed == true }).isEmpty, "failed with no previous is left out")

// MARK: legacy model of eaa82b75 (the reconcile before this round), for the simulation to show the bugs
struct LegacyState { var members: [String]; var snapshot: [String]; var pending: SourceRemovalPending? }
func legacyPass(_ st: inout LegacyState, source: [String], day: String, identity: (String) -> String?) -> Set<String> {
    let R = SourceReconciler.unique(source)
    let S = st.snapshot
    let Sset = Set(S), Rset = Set(R)
    let removals = Sset.subtracting(Rset)
    var applied = Set<String>(), held = Set<String>(), newPending: SourceRemovalPending? = nil
    if !removals.isEmpty {
        switch SourceRemovalGuard.decide(removals: removals, snapshot: Sset, pending: st.pending, day: day) {
        case .apply: applied = removals
        case .hold(let rec): held = removals; newPending = rec
        }
    }
    let removed = Set(st.members).intersection(applied)
    let keptAfter = st.members.filter { !applied.contains($0) }
    let current = Set(st.members)
    var gate = SetGate()
    for r in keptAfter { if let i = identity(r) { _ = gate.admit(i) } }
    var additions: [String] = []
    for x in R where !Sset.contains(x) && !current.contains(x) {
        if let i = identity(x), !gate.admit(i) { continue }
        additions.append(x)
    }
    st.members = keptAfter + additions
    st.snapshot = held.isEmpty ? R : S + R.filter { !Sset.contains($0) }
    st.pending = newPending
    return removed
}

// Legacy self-check: the reviewer's id-swap case must lose songs on the old model.
var legacyLoss = LegacyState(members: ["a1", "b1", "c1", "d1"], snapshot: ["a1", "b1", "c1", "d1"], pending: nil)
_ = legacyPass(&legacyLoss, source: ["a2", "b2", "c2", "d2"], day: "d1", identity: firstCharIdentity)
_ = legacyPass(&legacyLoss, source: ["a2", "b2", "c2", "d2"], day: "d2", identity: firstCharIdentity)
_ = legacyPass(&legacyLoss, source: ["a2", "b2", "c2", "d2"], day: "d3", identity: firstCharIdentity)
check(legacyLoss.members.isEmpty, "legacy model empties the pocket on an id swap (the bug)")

// MARK: randomized two-device simulation
struct RNG: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s >> 33 }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    mutating func chance(_ percent: Int) -> Bool { int(100) < percent }
}

/// Returns the first violated invariant (with the step), or nil when the whole run holds.
enum Mutant { case none, neverRemove, unconditionalAdd }

func runSeed(_ seed: UInt64, legacy: Bool, mutant: Mutant = .none, steps: Int = 250) -> String? {
    var rng = RNG(s: seed &* 2654435761 &+ 97)
    let recs = (0..<8).map { "r\($0)" }
    var cur: [String: String] = [:]
    var version: [String: Int] = [:]
    func newId(_ r: String) -> String { version[r, default: 0] += 1; return "\(r)#\(version[r]!)" }
    var srcOrder: [String] = Array(recs.prefix(4))
    for r in srcOrder { cur[r] = newId(r) }
    func currentIds() -> [String] { srcOrder.compactMap { cur[$0] } }
    var members = currentIds()
    var doc = LegacyState(members: members, snapshot: members, pending: nil)  // shared document (both models)
    var local: [String: SourceLocalRecord] = ["A": SourceLocalRecord(seen: members, pending: nil),
                                             "B": SourceLocalRecord(seen: members, pending: nil)]
    var seenEver: [String: Set<String>] = ["A": Set(members), "B": Set(members)]
    var deletedIds = Set<String>(), deletedRecs = Set<String>()
    var listenerAdded = Set<String>()      // every id the listener added (own-only or source-present)
    var ownOnly = Set<String>()            // ids the listener added that the source never has
    var missingDays: [String: [String: Set<String>]] = ["A": [:], "B": [:]]   // per device: days an id was missing
    var heldKey: [String: [String]?] = ["A": nil, "B": nil]                    // the held set those days belong to
    var history: [[String]] = [members]
    let lag = 1 + rng.int(3)
    var day = 1

    for step in 0..<steps {
        let action = rng.int(100)
        if action < 34 {
            let dev = rng.chance(60) ? "A" : "B"
            if rng.chance(8) { continue }                       // failed read: the reconciler never runs
            let view = dev == "A" ? currentIds() : history[max(0, history.count - lag)]
            let before = doc.members
            let seenBefore = seenEver[dev, default: []]
            var removed: Set<String> = []
            let dayStr = "d\(day)"
            let snapBefore = doc.snapshot
            if legacy {
                removed = legacyPass(&doc, source: view, day: dayStr, identity: simIdentity)
            } else {
                let out = SourceReconciler.reconcile(members: doc.members, snapshot: doc.snapshot, source: view,
                                                     local: local[dev], day: dayStr,
                                                     identity: simIdentity, gate: SetGate())
                doc.members = out.members
                doc.snapshot = out.snapshot
                local[dev] = out.local
                removed = out.removed
                if mutant == .neverRemove {            // mutant: a source pass never removes anything
                    doc.members = before
                    doc.snapshot = snapBefore
                    removed = []
                }
            }
            // I6: a song the listener added and the source never has is never removed by a source pass.
            for x in ownOnly where before.contains(x) && !doc.members.contains(x) {
                return "step \(step) I6 listener-only \(x) removed by a source pass"
            }
            // Liveness: a song this device has seen, that is missing at the source on 3 distinct days of good
            // reads, and that the listener did not add, must be gone.
            if !legacy {
                let lv = local[dev]?.seen ?? []
                // Liveness is per RECORDING: a row whose recording is still at the source under another id is
                // kept by the ambiguity rule (see SourceReadRules step 1), so it is not "missing".
                let viewRecordings = Set(view.compactMap(simIdentity))
                // The guard restarts its day count when the held set changes (same songs on 3 days), so count
                // only while the held set is unchanged.
                let key = local[dev]?.pending?.songIds
                var md = heldKey[dev] == key ? (missingDays[dev] ?? [:]) : [:]
                heldKey[dev] = key
                // The backstop (a non-empty read never empties a non-empty collection) keeps the last songs when
                // every remaining song is missing: liveness does not apply to that pass. Reason: such a pass is a
                // full-collection drop that the backstop deliberately holds, so a 3-day count there would be a
                // wrong expectation of removal, not a liveness bug. Liveness is per recording for the same reason:
                // the ambiguity rule keeps a row whose recording the source still has under another id.
                let emptyingPass = !view.isEmpty && !doc.members.isEmpty && doc.members.allSatisfy { !view.contains($0) && !viewRecordings.contains(simIdentity($0) ?? "") }
                for x in Set(doc.members) {
                    if emptyingPass || view.contains(x) || viewRecordings.contains(simIdentity(x) ?? "") || listenerAdded.contains(x) {
                        md[x] = nil; continue
                    }
                    if lv.contains(x) { md[x, default: []].insert(dayStr) }
                    if (md[x]?.count ?? 0) >= 3 {
                        return "step \(step) L \(dev) kept \(x) missing at the source for 3 days"
                    }
                }
                missingDays[dev] = md
            }
            seenEver[dev, default: []].formUnion(view)
            // I4: a device removes only what it had seen before this pass.
            if !removed.isSubset(of: seenBefore) {
                return "step \(step) I4 \(dev) removed unseen \(removed.subtracting(seenBefore).sorted())"
            }
            // I1: every recording in this device's view, not deleted by the listener, has a row.
            for r in Set(view.compactMap(simIdentity)) where !deletedRecs.contains(r) {
                if !doc.members.contains(where: { simIdentity($0) == r }) {
                    return "step \(step) I1 \(dev) lost recording \(r) (view \(view), rows \(doc.members))"
                }
            }
            // I2: a listener delete never returns.
            if let back = doc.members.first(where: { deletedIds.contains($0) }) {
                return "step \(step) I2 deleted id \(back) came back"
            }
            // I3: surviving rows keep their order.
            let survivorsBefore = before.filter { doc.members.contains($0) }
            let survivorsAfter = doc.members.filter { before.contains($0) }
            if survivorsBefore != survivorsAfter { return "step \(step) I3 order changed" }
            // I5: a non-empty view never leaves the collection empty unless the listener deleted every recording.
            if !view.isEmpty && doc.members.isEmpty && !Set(view.compactMap(simIdentity)).isSubset(of: deletedRecs) {
                return "step \(step) I5 collection empty while source has songs"
            }
        } else if action < 44 {
            if let m = doc.members.randomElement(using: &rng) {
                doc.members.removeAll { $0 == m }
                deletedIds.insert(m)
                if let r = simIdentity(m) { deletedRecs.insert(r) }
            }
        } else if action < 52 {
            if !legacy && rng.chance(40) {
                // A listener-only song: the source does not have it. Write-back is offered only when the
                // snapshot does not already record it as upstream (the alreadyUpstream decision).
                if let r = recs.randomElement(using: &rng) {
                    let x = newId(r)
                    doc.members.append(x)
                    ownOnly.insert(x)
                    listenerAdded.insert(x)
                    doc.snapshot = mutant == .unconditionalAdd
                        ? doc.snapshot + [x]
                        : SourceListenerAdds.snapshotAfterAdds(added: [x], members: doc.members, snapshot: doc.snapshot,
                                                               source: Set(currentIds()), identity: simIdentity)
                    if doc.snapshot.contains(x) { return "step \(step) listener add \(x) would be alreadyUpstream (never offered to write-back)" }
                }
            } else if let r = srcOrder.randomElement(using: &rng), let id = cur[r], !doc.members.contains(id) {
                doc.members.append(id)
                deletedIds.remove(id)
                listenerAdded.insert(id)
                if !legacy {
                    doc.snapshot = mutant == .unconditionalAdd
                        ? (doc.snapshot.contains(id) ? doc.snapshot : doc.snapshot + [id])
                        : SourceListenerAdds.snapshotAfterAdds(added: [id], members: doc.members, snapshot: doc.snapshot,
                                                               source: Set(currentIds()), identity: simIdentity)
                }
            }
        } else if action < 60 {
            if let r = srcOrder.randomElement(using: &rng) {
                srcOrder.removeAll { $0 == r }
                cur[r] = nil
            }
        } else if action < 68 {
            let absent = recs.filter { cur[$0] == nil }
            if let r = absent.randomElement(using: &rng) {
                cur[r] = newId(r)
                srcOrder.insert(r, at: rng.int(srcOrder.count + 1))
            }
        } else if action < 76 {
            if let r = srcOrder.randomElement(using: &rng) { cur[r] = newId(r) }
        } else if action < 80 {
            for i in stride(from: srcOrder.count - 1, to: 0, by: -1) {
                srcOrder.swapAt(i, rng.int(i + 1))
            }
        } else if action < 84 {
            day += 1
            history.append(currentIds())
        } else if action < 86 && !legacy {
            local["B"] = nil                                 // B's local file lost
        }
    }
    return nil
}

let seedCount = CommandLine.arguments.count > 1 ? Int(CommandLine.arguments[1]) ?? 3000 : 3000
var newFailures: [String] = []
var legacyFailures: [String] = []
var neverRemoveFailures: [String] = []
var unconditionalFailures: [String] = []
for seed in 1...UInt64(seedCount) {
    if let why = runSeed(seed, legacy: false) { newFailures.append("seed \(seed): \(why)") }
    if let why = runSeed(seed, legacy: true) { legacyFailures.append("seed \(seed): \(why)") }
    if let why = runSeed(seed, legacy: false, mutant: .neverRemove) { neverRemoveFailures.append("seed \(seed): \(why)") }
    if let why = runSeed(seed, legacy: false, mutant: .unconditionalAdd) { unconditionalFailures.append("seed \(seed): \(why)") }
}
print("simulation seeds=\(seedCount) new-model failures=\(newFailures.count) legacy-model failures=\(legacyFailures.count)")
print("mutant never-remove failures=\(neverRemoveFailures.count) mutant unconditional-add failures=\(unconditionalFailures.count)")
for line in newFailures.prefix(5) { print("  new: \(line)") }
for line in neverRemoveFailures.prefix(2) { print("  never-remove: \(line)") }
for line in unconditionalFailures.prefix(2) { print("  unconditional-add: \(line)") }
check(newFailures.isEmpty, "simulation: the new model holds every invariant")
check(!legacyFailures.isEmpty, "simulation: the legacy model fails (the sim can see the bugs)")
check(!neverRemoveFailures.isEmpty, "mutant never-remove goes red")
check(!unconditionalFailures.isEmpty, "mutant unconditional-add goes red")

// Ratio: the guard counts source songs only. Four source songs and five listener-only adds; the source reads empty.
let ratioMembers = ["a1", "b1", "c1", "d1", "x1", "x2", "x3", "x4", "x5"]
let ratio = reconcileNew(ratioMembers, ["a1", "b1", "c1", "d1"], [],
                         SourceLocalRecord(seen: ["a1", "b1", "c1", "d1"], pending: nil), identity: { $0.hasPrefix("x") ? "x" : firstCharIdentity($0) })
check(ratio.removed.isEmpty && ratio.heldRemovals.count == 4, "listener adds do not dilute the guard: 4 of 4 source songs held")
check(ratio.members == ratioMembers, "listener-only songs stay")
// Denominator is the source songs that are still members. Eight source songs, the listener deleted four, the source reads
// empty: the other four are the whole denominator, so all four are held.
let eight = ["s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8"]
let deletedByListener = reconcileNew(["s1", "s2", "s3", "s4"], eight, [],
                                     SourceLocalRecord(seen: eight, pending: nil), identity: firstCharIdentity)
check(deletedByListener.removed.isEmpty && deletedByListener.heldRemovals.count == 4,
      "ratio counts current source members: 4 of 4 remaining held after the listener deleted 4 of 8")

// Backstop: a non-empty read never empties a non-empty collection.
let backstop = reconcileNew(["a1"], ["a1", "x1"], ["x1"], SourceLocalRecord(seen: ["a1", "x1"], pending: nil))
check(backstop.members == ["a1"] && backstop.removed.isEmpty, "a non-empty read never empties a non-empty collection")
// ...but a collection the listener emptied stays empty: the listener's delete is not returned.
let emptied = reconcileNew([], ["a1"], ["a1"], SourceLocalRecord(seen: ["a1"], pending: nil))
check(emptied.members.isEmpty, "a listener delete of everything is not returned")

// Convert seeds the source ids as seen here: a lagging view that lacks 1 of 6 removes that one at once.
let sixIds = ["s1", "s2", "s3", "s4", "s5", "s6"]
let fiveIds = ["s1", "s2", "s3", "s4", "s5"]
let seededFirst = reconcileNew(sixIds, sixIds, fiveIds, SourceLocalRecord(seen: sixIds, pending: nil))
check(seededFirst.removed == ["s6"] && seededFirst.heldRemovals.isEmpty && seededFirst.members == fiveIds,
      "after convert, a lagging view removes the one missing song at once (1 of 6 is not suspicious)")
let unseededFirst = reconcileNew(sixIds, sixIds, fiveIds, nil)
check(unseededFirst.members == sixIds, "without the seed, a first sync removes nothing (today's bug)")
let seededEmpty = reconcileNew(sixIds, sixIds, [], SourceLocalRecord(seen: sixIds, pending: nil))
check(seededEmpty.members == sixIds && seededEmpty.heldRemovals.count == 6,
      "after convert, an empty read holds all six songs")

// Tombstone: the listener deletes x1, the source swaps it to x2, the listener re-adds x2, the source swaps back to x1.
let tA = reconcileNew([], ["x1"], ["x2"], SourceLocalRecord(seen: ["x1"], pending: nil))
let tSnap = SourceListenerAdds.snapshotAfterAdds(added: ["x2"], members: ["x2"], snapshot: tA.snapshot,
                                                 source: ["x2"], identity: firstCharIdentity)
check(Set(tSnap) == Set(["x1", "x2"]), "a listener re-add does not clear the tombstone (a stale view must not bring the delete back)")
let tC = reconcileNew(["x2"], tSnap, ["x1"], tA.local)
check(tC.members == ["x2"] && tC.removed.isEmpty, "the recording stays where the listener re-added it when the source swaps back")

// Listener-only songs are not recorded in the snapshot; source-present songs are.
check(SourceListenerAdds.snapshotAfterAdds(added: ["z9"], members: ["a1", "z9"], snapshot: ["a1"],
                                           source: ["a1"], identity: firstCharIdentity) == ["a1"],
      "a listener-only song is not recorded in the snapshot")

// Write-back nil tracks: the decision was removed; the abort is documented in PlaylistWriteBack.swift.

print("passes=\(passes) failures=\(failures)")
exit(failures == 0 ? 0 : 1)
