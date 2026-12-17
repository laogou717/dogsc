import AudioToolbox
import CoreAudio
import Foundation

/// AVPlayer.preroll prepares the media but leaves an idle output device
/// asleep. Give local hardware a short head start without starting the
/// movie, reading samples, touching the input node, or moving either clock.
@MainActor
final class PreviewOutputWarmup {
    private var worker: Task<Void, Never>?
    private var generation: UInt64 = 0
    var pending: Bool { worker != nil }

    private var lastActivity = ContinuousClock.now
    private var lastEditorInput = ContinuousClock.now
    private(set) var wantsInteractionWake = false

    func noteEditorInput() {
        // Sampled only by the USB worker. No device queries on UI events.
        if pending { lastEditorInput = .now }
    }

    func begin(afterPlayback: Bool = false) {
        wantsInteractionWake = false
        lastActivity = .now
        guard worker == nil else { return }
        generation &+= 1
        let token = generation
        worker = Task.detached(priority: .utility) { [weak self] in
            // Most quick pauses end before the system releases the player’s
            // audio device. Avoid opening a second client on those restarts.
            if afterPlayback {
                try? await Task.sleep(for: .milliseconds(700))
            }
            await Self.prepareOutput(afterPlayback: afterPlayback, lastActivity: { [weak self] includeInput in
                guard let self, self.generation == token else { return nil }
                return includeInput ? max(self.lastActivity, self.lastEditorInput) : self.lastActivity
            }, onUSBTimeout: { [weak self] in
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.wantsInteractionWake = true
            })
            await self?.finish(token)
        }
    }

    private func finish(_ token: UInt64) {
        if generation == token { worker = nil }
    }

    func cancel() {
        wantsInteractionWake = false
        worker?.cancel()
        worker = nil
    }

    deinit { worker?.cancel() }

    nonisolated static func eligible(transport: UInt32, running: UInt32, afterPlayback: Bool = false) -> Bool {
        // Only bridge our own pause on the slow USB route. Built-in hardware
        // and other apps' active devices need no extra client on pause.
        if afterPlayback { return transport == kAudioDeviceTransportTypeUSB }
        guard running == 0 else { return false }
        // Never wake remote speakers, switch wireless headphones or start a virtual
        // routing device merely because a project opened.
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeThunderbolt: return true
        default: return false
        }
    }

    private nonisolated static func property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private nonisolated static var output: AudioObjectID? {
        property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
    }

    nonisolated static func standbyDuration(transport: UInt32, conservingPower: Bool) -> Duration {
        transport == kAudioDeviceTransportTypeUSB && !conservingPower ? .seconds(90) : .seconds(12)
    }

    private nonisolated static var conservingPower: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }

    private nonisolated static func prepareOutput(
        afterPlayback: Bool, lastActivity: @MainActor @Sendable (Bool) -> ContinuousClock.Instant?,
        onUSBTimeout: @MainActor @Sendable () -> Void
    ) async {
        guard !Task.isCancelled, let device = output,
              let transport = property(device, kAudioDevicePropertyTransportType),
              !afterPlayback || !conservingPower else { return }
        // An earlier player can still own the USB device during open or
        // reactivation. Wait for it to go idle instead of adding a client.
        while !Task.isCancelled {
            guard let running = property(device, kAudioDevicePropertyDeviceIsRunningSomewhere) else { return }
            if eligible(transport: transport, running: running, afterPlayback: afterPlayback) { break }
            guard transport == kAudioDeviceTransportTypeUSB, !conservingPower, output == device,
                  let last = await lastActivity(true), last.duration(to: .now) < standbyDuration(transport: transport, conservingPower: false)
            else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
        guard !Task.isCancelled, output == device else { return }
        // Pin an output-only Audio Unit to this device. A default-output
        // change must never carry this warmup over to a new route. The audio
        // callback does no allocation, locking, media reads or actor hops.
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance else { return }
        defer { AudioComponentInstanceDispose(unit) }
        var target = device
        var silence = AURenderCallbackStruct(inputProc: { _, flags, _, _, _, buffers in
            flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            if let buffers {
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
            }
            return noErr
        }, inputProcRefCon: nil)
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &target, UInt32(MemoryLayout.size(ofValue: target))) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &silence, UInt32(MemoryLayout.size(ofValue: silence))) == noErr,
              AudioUnitInitialize(unit) == noErr else { return }
        defer { AudioUnitUninitialize(unit) }
        guard !Task.isCancelled, output == device, AudioOutputUnitStart(unit) == noErr else { return }
        defer { AudioOutputUnitStop(unit) }
        // Editing a folder, typing or working in the inspector should keep
        // a slow USB route ready too. Leave the shorter power-saving and
        // non-USB windows tied to transport actions only.
        while !Task.isCancelled, output == device {
            let saving = conservingPower
            if afterPlayback && saving { return }
            guard let last = await lastActivity(transport == kAudioDeviceTransportTypeUSB && !saving) else { return }
            let remaining = standbyDuration(transport: transport, conservingPower: saving) - last.duration(to: .now)
            guard remaining > .zero else {
                if transport == kAudioDeviceTransportTypeUSB && !saving { await onUSBTimeout() }
                return
            }
            do { try await Task.sleep(for: min(.seconds(2), remaining)) }
            catch { return }
        }
    }
}
