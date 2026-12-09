import Foundation
import AVFoundation
import ARKit
import CoreMedia
import QuartzCore
import Combine

struct CameraLockSnapshot: Equatable {
    let iso: Float
    let exposureDurationSeconds: Double
    let redGain: Float
    let greenGain: Float
    let blueGain: Float
    let colorTemperatureKelvin: Float
    let tint: Float
    let lensPosition: Float
    let videoHDRDisabled: Bool
    let globalToneMappingDisabled: Bool

    var shutterDisplayString: String {
        guard exposureDurationSeconds > 0 else { return "—" }
        if exposureDurationSeconds < 1.0 {
            let denom = Int(round(1.0 / exposureDurationSeconds))
            return "1/\(max(1, denom))s"
        } else {
            return String(format: "%.2fs", exposureDurationSeconds)
        }
    }

    var summaryString: String {
        let kelvin = Int(round(colorTemperatureKelvin))
        let hdrTag = videoHDRDisabled ? "HDR OFF" : "HDR ON"
        return "ISO \(Int(round(iso))) • \(shutterDisplayString) • \(kelvin)K • F \(String(format: "%.2f", lensPosition)) • \(hdrTag)"
    }
}

/// Manages strict manual hardware locks on the ARKit primary camera to prevent
/// auto-exposure drift, auto-white-balance shifts, dynamic Video HDR tone mapping,
/// and focus breathing across 360° panorama tiles.
final class CameraLockController: ObservableObject {
    @Published private(set) var isLocked: Bool = false
    @Published private(set) var snapshot: CameraLockSnapshot?
    @Published private(set) var statusText: String = "Auto (locks on first shot)"
    @Published private(set) var driftCorrectionCount: Int = 0

    private let lockQueue = DispatchQueue(label: "com.sphere360.cameralock", qos: .userInteractive)
    private var useUltraWideDevice: Bool = false

    // Locked target hardware values (accessed exclusively on lockQueue)
    private var internalIsLocked: Bool = false
    private var lockedDuration: CMTime = CMTime(value: 1, timescale: 120)
    private var lockedISO: Float = 100.0
    private var lockedGains = AVCaptureDevice.WhiteBalanceGains(redGain: 1.5, greenGain: 1.0, blueGain: 1.5)
    private var lockedLensPosition: Float = 0.85
    private var lastEnforceTime: CFTimeInterval = 0

    func setActiveLens(isUltraWide: Bool) {
        lockQueue.sync {
            self.useUltraWideDevice = isUltraWide
        }
    }

    /// Returns the active AVCaptureDevice: Ultra-Wide 0.5x when in fast 0.5x mode,
    /// or ARKit's primary 1x wide camera otherwise.
    private func primaryCaptureDevice() -> AVCaptureDevice? {
        if useUltraWideDevice,
           let ultraWide = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) {
            return ultraWide
        }
        if let arDevice = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera {
            return arDevice
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    /// Disables dynamic Video HDR and global tone mapping immediately when the AR session starts,
    /// before locking exposure/WB/focus.
    func prepareDeviceForPanorama() {
        lockQueue.async { [weak self] in
            guard let self, let device = self.primaryCaptureDevice() else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                self.disableDynamicToneMapping(on: device)

                if device.isGeometricDistortionCorrectionSupported {
                    device.isGeometricDistortionCorrectionEnabled = true
                }
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusText = "Camera config warning: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Captures the current settled exposure, white balance, and focus values and forces
    /// explicit manual/custom modes so ARKit cannot silently drift between shots.
    func lockAllParameters(completion: ((Bool) -> Void)? = nil) {
        lockQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let ok = self.applyFullLockOnQueue()
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    /// Synchronously applies the full hardware lock (called automatically on Shot #1 so
    /// subsequent frames cannot race against an unlocked sensor).
    @discardableResult
    func lockAllParametersSync() -> Bool {
        return lockQueue.sync {
            self.applyFullLockOnQueue()
        }
    }

    private func applyFullLockOnQueue() -> Bool {
        guard let device = self.primaryCaptureDevice() else {
            return false
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            // 1. Disable Video HDR & global tone mapping FIRST so tone curves stay static
            self.disableDynamicToneMapping(on: device)

            // 2. Clamp and lock custom exposure (ISO + shutter duration)
            let minDuration = device.activeFormat.minExposureDuration
            let maxDuration = device.activeFormat.maxExposureDuration
            var targetDuration = device.exposureDuration
            if CMTimeCompare(targetDuration, minDuration) < 0 {
                targetDuration = minDuration
            } else if CMTimeCompare(targetDuration, maxDuration) > 0 {
                targetDuration = maxDuration
            }

            var targetISO = min(max(device.iso, device.activeFormat.minISO), device.activeFormat.maxISO)

            // Sky protection: auto-exposure from the first shot often clips bright skies when
            // that shot faces trees or ground, so expose a little darker than it chose.
            let biasStops = UserDefaults.standard.object(forKey: "orbit_skyProtect") as? Double ?? 0.7
            // Only for bright scenes (shutter faster than 1/60 s): indoors it just adds noise.
            let isBrightScene = CMTimeGetSeconds(targetDuration) < (1.0 / 60.0)
            if biasStops > 0.01 && isBrightScene {
                let factor = pow(2.0, -biasStops)
                let minSeconds = CMTimeGetSeconds(minDuration)
                var seconds = CMTimeGetSeconds(targetDuration) * factor
                if seconds < minSeconds {
                    // Shutter is already at its fastest: make up the difference with ISO.
                    targetISO = max(device.activeFormat.minISO, targetISO * Float(seconds / minSeconds))
                    seconds = minSeconds
                }
                targetDuration = CMTimeMakeWithSeconds(seconds, preferredTimescale: 1_000_000)
            }

            if device.isExposureModeSupported(.custom) {
                device.setExposureModeCustom(duration: targetDuration, iso: targetISO, completionHandler: nil)
            } else if device.isExposureModeSupported(.locked) {
                device.exposureMode = .locked
            }

            // 3. Clamp and lock explicit white balance gains
            let rawGains = device.deviceWhiteBalanceGains
            let maxGain = max(1.0, device.maxWhiteBalanceGain)
            let clampedGains = AVCaptureDevice.WhiteBalanceGains(
                redGain: min(max(rawGains.redGain, 1.0), maxGain),
                greenGain: min(max(rawGains.greenGain, 1.0), maxGain),
                blueGain: min(max(rawGains.blueGain, 1.0), maxGain)
            )

            if device.isWhiteBalanceModeSupported(.locked) {
                device.setWhiteBalanceModeLocked(with: clampedGains, completionHandler: nil)
            }

            // 4. Lock focus at current lens position (or hyperfocal ~0.85 if unsettled)
            let rawLens = device.lensPosition
            let clampedLens: Float = (rawLens > 0.02 && rawLens <= 1.0) ? rawLens : 0.85
            if device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: clampedLens, completionHandler: nil)
            }

            self.internalIsLocked = true
            self.lockedDuration = targetDuration
            self.lockedISO = targetISO
            self.lockedGains = clampedGains
            self.lockedLensPosition = clampedLens

            let tempTint = device.temperatureAndTintValues(for: clampedGains)
            let hdrDisabled = !device.isVideoHDREnabled
            let gtmDisabled = device.activeFormat.isGlobalToneMappingSupported ? !device.isGlobalToneMappingEnabled : true

            let newSnapshot = CameraLockSnapshot(
                iso: targetISO,
                exposureDurationSeconds: CMTimeGetSeconds(targetDuration),
                redGain: clampedGains.redGain,
                greenGain: clampedGains.greenGain,
                blueGain: clampedGains.blueGain,
                colorTemperatureKelvin: tempTint.temperature,
                tint: tempTint.tint,
                lensPosition: clampedLens,
                videoHDRDisabled: hdrDisabled,
                globalToneMappingDisabled: gtmDisabled
            )

            DispatchQueue.main.async {
                self.isLocked = true
                self.snapshot = newSnapshot
                self.statusText = newSnapshot.summaryString
            }
            return true
        } catch {
            DispatchQueue.main.async {
                self.statusText = "Lock failed: \(error.localizedDescription)"
            }
            return false
        }
    }

    /// Periodically verifies that ARKit has not silently overridden our custom exposure,
    /// white balance, focus, or Video HDR settings, and immediately re-applies them if needed.
    func enforceLockIfDrifted(force: Bool = false) {
        let now = CACurrentMediaTime()
        if !force && (now - lastEnforceTime) < 0.25 {
            return
        }
        lastEnforceTime = now

        lockQueue.async { [weak self] in
            guard let self, self.internalIsLocked, let device = self.primaryCaptureDevice() else { return }

            let durationDelta = abs(CMTimeGetSeconds(device.exposureDuration) - CMTimeGetSeconds(self.lockedDuration))
            let isoDelta = abs(device.iso - self.lockedISO)
            let gains = device.deviceWhiteBalanceGains
            let wbDelta = max(
                abs(gains.redGain - self.lockedGains.redGain),
                max(abs(gains.greenGain - self.lockedGains.greenGain), abs(gains.blueGain - self.lockedGains.blueGain))
            )
            let lensDelta = abs(device.lensPosition - self.lockedLensPosition)

            let hdrDrifted = device.activeFormat.isVideoHDRSupported && device.isVideoHDREnabled
            let gtmDrifted = device.activeFormat.isGlobalToneMappingSupported && device.isGlobalToneMappingEnabled
            let exposureDrifted = (device.isExposureModeSupported(.custom) && device.exposureMode != .custom)
                || durationDelta > 0.0005
                || isoDelta > 2.0
            let wbDrifted = (device.isWhiteBalanceModeSupported(.locked) && device.whiteBalanceMode != .locked)
                || wbDelta > 0.03
            let focusDrifted = device.isFocusModeSupported(.locked)
                && (device.focusMode != .locked || lensDelta > 0.02)

            guard hdrDrifted || gtmDrifted || exposureDrifted || wbDrifted || focusDrifted else {
                return
            }

            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                self.disableDynamicToneMapping(on: device)

                if exposureDrifted && device.isExposureModeSupported(.custom) {
                    device.setExposureModeCustom(duration: self.lockedDuration, iso: self.lockedISO, completionHandler: nil)
                }
                if wbDrifted && device.isWhiteBalanceModeSupported(.locked) {
                    device.setWhiteBalanceModeLocked(with: self.lockedGains, completionHandler: nil)
                }
                if focusDrifted && device.isFocusModeSupported(.locked) {
                    device.setFocusModeLocked(lensPosition: self.lockedLensPosition, completionHandler: nil)
                }

                DispatchQueue.main.async {
                    self.driftCorrectionCount += 1
                }
            } catch {
                // Non-fatal: will retry on next frame interval
            }
        }
    }

    /// Releases hardware locks back to continuous auto modes (used when resetting a capture).
    func unlockAllParameters() {
        lockQueue.async { [weak self] in
            guard let self, let device = self.primaryCaptureDevice() else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                self.disableDynamicToneMapping(on: device)

                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                self.internalIsLocked = false

                DispatchQueue.main.async {
                    self.isLocked = false
                    self.snapshot = nil
                    self.driftCorrectionCount = 0
                    self.statusText = "Auto (locks on first shot)"
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusText = "Unlock warning: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Reads current live camera exposure values for per-tile metadata.
    func currentExposureValues() -> (iso: Float, duration: Double) {
        if let snap = snapshot, isLocked {
            return (snap.iso, snap.exposureDurationSeconds)
        }
        guard let device = primaryCaptureDevice() else {
            return (100.0, 1.0 / 60.0)
        }
        return (device.iso, CMTimeGetSeconds(device.exposureDuration))
    }

    private func disableDynamicToneMapping(on device: AVCaptureDevice) {
        if device.activeFormat.isVideoHDRSupported {
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.isVideoHDREnabled {
                device.isVideoHDREnabled = false
            }
        }
        if device.activeFormat.isGlobalToneMappingSupported && device.isGlobalToneMappingEnabled {
            device.isGlobalToneMappingEnabled = false
        }
    }
}
