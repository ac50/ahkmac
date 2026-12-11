import AhkMacCore
import AppKit
import Foundation

/// What `PasteboardBackup.take()` saved. `items` keeps one entry per original
/// pasteboard item, in order; an entry may be empty when none of its types could be read.
struct PasteboardSnapshot {
    /// `.empty`: the pasteboard had no items. `.concealed`: an item carried
    /// `ConcealedType`, so nothing was read; restoring only clears. `.data`: `items` holds
    /// the saved bytes.
    enum Kind { case empty, concealed, data }
    let kind: Kind
    let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]
    let byteCount: Int
    /// Types dropped by `PasteboardPolicy`, then types whose data read returned nil.
    let skippedTypes: [String]
    /// The pasteboard's change count once the read was done; anything written later moves it.
    let changeCount: Int
}

enum BackupFailure: Error { case changedDuringRead, nothingReadable }

/// Spec 5.5 steps 1, 2, 4 and 6 on `NSPasteboard.general`. Call every function from the
/// action queue only, never the main thread or the event-tap callback: `take()` waits
/// for the source app to provide its data, which can take seconds (Word rendering a PDF).
/// Results go to `Debug.log` only; beeps and notices are the caller's decision.
enum PasteboardBackup {
    private static let sourceID = "io.github.ac50.ahkmac"

    /// Step 1: true when macOS 15.4+ reports `.alwaysDeny`. Reads no content and
    /// shows no prompt. Always false below 15.4.
    static func isReadDenied() -> Bool {
        if #available(macOS 15.4, *) {
            return NSPasteboard.general.accessBehavior == .alwaysDeny
        }
        return false
    }

    /// For `--debug`: the access behavior's case name, or "unavailable" below macOS 15.4.
    static func accessBehaviorName() -> String {
        guard #available(macOS 15.4, *) else { return "unavailable" }
        let behavior = NSPasteboard.general.accessBehavior
        switch behavior {
        case .default: return "default"
        case .ask: return "ask"
        case .alwaysAllow: return "alwaysAllow"
        case .alwaysDeny: return "alwaysDeny"
        @unknown default: return "unknown(\(behavior.rawValue))"
        }
    }

    /// Step 2: backs up the pasteboard as `PasteboardPolicy.plan` allows. A concealed
    /// pasteboard is not read at all. Fails when the pasteboard changed while being read,
    /// when its items could not be retrieved, or when it listed types but no data could
    /// be read.
    ///
    /// Known accepted risk (spec 5.5): `data(forType:)` raises an Objective-C exception
    /// (`NSPasteboardCommunicationException`) on pasteboard errors other than a timeout.
    /// Swift cannot catch it, so ahkmac would crash; this is rare and only on this path.
    static func take() -> Result<PasteboardSnapshot, BackupFailure> {
        let pb = NSPasteboard.general
        let start = ProcessInfo.processInfo.systemUptime
        let before = pb.changeCount
        // nil means reading the items failed, not an empty pasteboard: treating it as
        // empty would let restore() clear content that was never backed up.
        guard let pbItems = pb.pasteboardItems else {
            Debug.log("pasteboard backup: failed (nothingReadable), pasteboardItems returned nil")
            return .failure(.nothingReadable)
        }
        let itemTypes = pbItems.map { $0.types.map(\.rawValue) }
        let plan = PasteboardPolicy.plan(itemTypes: itemTypes)

        let kind: PasteboardSnapshot.Kind
        var items: [[(type: NSPasteboard.PasteboardType, data: Data)]] = []
        var skipped: [String] = []
        var bytes = 0
        switch plan {
        case .empty:
            kind = .empty
        case .concealed:
            kind = .concealed
        case .read(let lists):
            kind = .data
            var dropped: [String] = []
            var unreadable: [String] = []
            for (index, item) in pbItems.enumerated() {
                let allowed = lists[index]
                dropped += itemTypes[index].filter { !allowed.contains($0) }
                var pairs: [(type: NSPasteboard.PasteboardType, data: Data)] = []
                for raw in allowed {
                    let type = NSPasteboard.PasteboardType(raw)
                    guard let data = item.data(forType: type) else {
                        unreadable.append(raw)
                        continue
                    }
                    pairs.append((type: type, data: data))
                    bytes += data.count
                }
                items.append(pairs)
            }
            skipped = dropped + unreadable
        }

        let after = pb.changeCount
        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let snapshot = PasteboardSnapshot(kind: kind, items: items, byteCount: bytes, skippedTypes: skipped,
                                          changeCount: after)
        let outcome: Result<PasteboardSnapshot, BackupFailure>
        switch PasteboardPolicy.outcome(plan: plan,
                                        listedTypeCount: itemTypes.reduce(0) { $0 + $1.count },
                                        savedPairCount: items.reduce(0) { $0 + $1.count },
                                        changedDuringRead: after != before) {
        case .ok: outcome = .success(snapshot)
        case .changedDuringRead: outcome = .failure(.changedDuringRead)
        case .nothingReadable: outcome = .failure(.nothingReadable)
        }
        Debug.log("pasteboard backup: \(describe(outcome, snapshot.kind)), \(pbItems.count) items, "
            + "\(snapshot.byteCount) bytes, skipped [\(snapshot.skippedTypes.joined(separator: ", "))], \(ms) ms")
        return outcome
    }

    /// True when something wrote the pasteboard after `snapshot` was taken: writing the
    /// temporary path then would overwrite that new content, and restoring would lose it.
    static func changed(since snapshot: PasteboardSnapshot) -> Bool {
        let current = NSPasteboard.general.changeCount
        guard current != snapshot.changeCount else { return false }
        Debug.log("pasteboard: changeCount \(current) != \(snapshot.changeCount) since the backup")
        return true
    }

    /// Step 4: writes `path` as one item marked transient and auto-generated, kept off
    /// Universal Clipboard. Returns the change count after the write, for `restore`.
    static func writeTemporary(_ path: String) -> Int {
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(path, forType: .string)
        item.setData(Data(), forType: .init(PasteboardPolicy.transientType))
        item.setData(Data(), forType: .init(PasteboardPolicy.autoGeneratedType))
        item.setString(sourceID, forType: .init(PasteboardPolicy.sourceType))
        let written = pb.writeObjects([item])
        let count = pb.changeCount
        Debug.log("pasteboard temporary write: \(written ? "ok" : "failed"), changeCount \(count)")
        return count
    }

    /// Step 6: puts the backup back, only when nobody wrote the pasteboard since
    /// `writeTemporary` returned `expectedChangeCount`. An empty or concealed backup only
    /// clears. Returns false when it left the pasteboard alone or the write failed.
    static func restore(_ snapshot: PasteboardSnapshot, expectedChangeCount: Int) -> Bool {
        let pb = NSPasteboard.general
        let current = pb.changeCount
        guard current == expectedChangeCount else {
            Debug.log("pasteboard restore: skipped, changeCount \(current) != \(expectedChangeCount)")
            return false
        }
        switch snapshot.kind {
        case .empty, .concealed:
            pb.clearContents()
            Debug.log("pasteboard restore: cleared (\(snapshot.kind))")
            return true
        case .data:
            pb.clearContents()
            let objects = snapshot.items.compactMap { pairs -> NSPasteboardItem? in
                guard !pairs.isEmpty else { return nil }
                let item = NSPasteboardItem()
                for pair in pairs { item.setData(pair.data, forType: pair.type) }
                return item
            }
            guard !objects.isEmpty else {
                Debug.log("pasteboard restore: cleared, no saved data")
                return true
            }
            let written = pb.writeObjects(objects)
            Debug.log("pasteboard restore: \(written ? "wrote" : "failed to write") \(objects.count) items, "
                + "\(snapshot.byteCount) bytes")
            return written
        }
    }

    private static func describe(_ outcome: Result<PasteboardSnapshot, BackupFailure>,
                                 _ kind: PasteboardSnapshot.Kind) -> String {
        switch outcome {
        case .success: return "\(kind)"
        case .failure(let failure): return "failed (\(failure))"
        }
    }
}
