import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

extension AgentBridgeServer {
    func handleHeadless(_ method: String, _ p: [String: Any], store: EditorStore, duration: TimeInterval, placed: @escaping (UUID) -> Void, num: (String) -> Double?) async throws -> Any? {
        switch method {
        case "project.save":
            guard isHeadlessMode, let handler = headlessSaveHandler else {
                throw BridgeError(message: "project.save is only available in --headless-daemon mode; desktop GUI auto-saves automatically.")
            }
            let savedPath = try handler()
            return ["ok": true, "project": savedPath] as [String: Any]
        case "project.autoZoom":
            guard isHeadlessMode, let handler = headlessAutoZoomHandler else {
                throw BridgeError(message: "project.autoZoom is only available in --headless-daemon mode.")
            }
            return try await handler(p)
        case "export.video":
            guard isHeadlessMode, let handler = headlessExportHandler else {
                throw BridgeError(message: "export.video is disabled in desktop GUI mode (use ⌘E in DogSC). Launch with --headless-daemon or --headless-export for unattended export.")
            }
            return try await handler(p)
        case "headless.shutdown":
            guard isHeadlessMode, let handler = headlessShutdownHandler else {
                throw BridgeError(message: "headless.shutdown is only available in --headless-daemon mode.")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { handler() }
            return ["ok": true, "shuttingDown": true] as [String: Any]
        default:
            return nil
        }
    }
}
