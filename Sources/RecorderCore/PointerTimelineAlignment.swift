import Foundation

public enum PointerTimelineAlignment {
    public static func align(
        _ events: [PointerEventRecord],
        startOffset: TimeInterval,
        sourceStartTime: TimeInterval
    ) -> [PointerEventRecord] {
        let shift = max(startOffset, 0) - max(sourceStartTime, 0)
        if shift == 0 { return PointerEventTimelineOrdering.normalized(events) }
        var lastPreRoll: PointerEventRecord?
        var aligned: [PointerEventRecord] = []

        for event in PointerEventTimelineOrdering.normalized(events) {
            let time = event.time + shift
            guard time >= 0 else {
                if event.keyboardActivity == nil { lastPreRoll = event }
                continue
            }
            if aligned.isEmpty, let lastPreRoll, time > 0.000_001 {
                aligned.append(PointerEventRecord(
                    time: 0,
                    location: lastPreRoll.location,
                    kind: .move,
                    modifiers: lastPreRoll.modifiers,
                    cursorAssetID: lastPreRoll.cursorAssetID,
                    isDragging: lastPreRoll.isDragging
                ))
            }
            aligned.append(PointerEventRecord(
                time: max(time, 0),
                location: event.location,
                kind: event.kind,
                modifiers: event.modifiers,
                cursorAssetID: event.cursorAssetID,
                isDragging: event.isDragging,
                keyboardActivity: event.keyboardActivity
            ))
        }

        if aligned.isEmpty, let lastPreRoll {
            aligned.append(PointerEventRecord(
                time: 0,
                location: lastPreRoll.location,
                kind: .move,
                modifiers: lastPreRoll.modifiers,
                cursorAssetID: lastPreRoll.cursorAssetID,
                isDragging: lastPreRoll.isDragging
            ))
        }
        return aligned
    }
}
