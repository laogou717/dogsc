import CoreMedia
import Foundation
import ScreenCaptureKit

enum ScreenCaptureFrameMetadata {
    private static let statusKey = SCStreamFrameInfo.status.rawValue

    static func status(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ),
            CFArrayGetCount(attachments) > 0,
            let rawDictionary = CFArrayGetValueAtIndex(attachments, 0)
        else { return nil }

        let dictionary = Unmanaged<NSDictionary>
            .fromOpaque(rawDictionary)
            .takeUnretainedValue()
        guard let rawStatus = dictionary.object(forKey: statusKey) as? NSNumber else {
            return nil
        }
        return SCFrameStatus(rawValue: rawStatus.intValue)
    }
}
