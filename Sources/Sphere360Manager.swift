import Foundation
import ARKit
import AVFoundation
import CoreMedia
import CoreMotion
import SceneKit
import UIKit
import Combine
import simd
import os

enum LensMode: String, CaseIterable, Identifiable {
    case wide1x = "1x"
    case ultraWide05x = "0.5x"

    var id: String { rawValue }
    var subtitle: String {
        switch self {
        case .wide1x: return "1x ARKit • 26 shots"
        case .ultraWide05x: return "0.5x Fast • 12 shots"
        }
    }
}

enum StitchResolution: Int, CaseIterable, Identifiable {
    case uhd4K = 4096
    case uhd6K = 6144

    var id: Int { rawValue }
    var width: Int { rawValue }
    var height: Int { rawValue / 2 }
    var label: String {
        switch self {
        case .uhd4K: return "4K (4096×2048)"
        case .uhd6K: return "6K (6144×3072)"
        }
    }
}

struct CapturedTile: Identifiable {
    let id = UUID()
    let yPlaneData: Data
    let cbcrPlaneData: Data
    let yWidth: Int
    let yHeight: Int
    let yBytesPerRow: Int
    let cbcrWidth: Int
    let cbcrHeight: Int
    let cbcrBytesPerRow: Int
    let cameraTransform: simd_float4x4
    let intrinsics: simd_float3x3
    let iso: Float
    let exposureDuration: Double
    let targetIndex: Int?
    /// Estimated distance (m) to non-ground scenery, used for parallax compensation.
    var sceneDepth: Float = 10.0
}

struct SphereTarget: Identifiable {
    let id: Int
    let direction: simd_float3
    var isCaptured: Bool = false
}

/// Orchestrates dual-mode 360° capture:
/// - `1x` Wide (ARKit 6-DoF tracking, 26 targets)
/// - `0.5x` Ultra-Wide Fast Mode (AVCaptureSession 12MP 0.5x lens + 60Hz CoreMotion, 12 targets)
/// plus hardware camera locking, directional guidance, and Metal Soft-Voronoi multi-band stitching.
final class Sphere360Manager: NSObject, ObservableObject, ARSessionDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = ARSession()
    let ultraWideCaptureSession = AVCaptureSession()
    let lockController = CameraLockController()

    let isUltraWideAvailable: Bool = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) != nil

    @Published private(set) var lensMode: LensMode = .wide1x
    @Published private(set) var targets: [SphereTarget] = []
    @Published private(set) var capturedTiles: [CapturedTile] = []
    @Published private(set) var isAlignedWithTarget: Bool = false
    @Published private(set) var alignmentProgress: Float = 0.0
    @Published private(set) var nearestTargetAngleDegrees: Float = 180.0
    @Published private(set) var targetDirectionAngleRadians: Float = 0.0
    @Published private(set) var showDirectionArrow: Bool = false
    @Published private(set) var trackingStateText: String = "Initializing..."
    /// True from the moment a camera is (re)started until its first frame arrives.
    @Published private(set) var isCameraStarting: Bool = true
    @Published private(set) var isStitching: Bool = false
    @Published private(set) var stitchProgress: Float = 0.0
    @Published private(set) var stitchStatusMessage: String = ""
    @Published var stitchedImage: UIImage?
    /// The gallery entry for `stitchedImage` (every finished stitch is auto-saved).
    @Published var stitchedGalleryItem: GalleryItem?
    @Published var isPresentingViewer: Bool = false
    /// True while a screen covers the camera (gallery), so auto-capture can't fire behind it.
    var captureSuspended: Bool = false
    @Published var errorMessage: String?

    @Published var autoCaptureEnabled: Bool = true
    @Published var vignetteStrength: Float = 0.16
    @Published var sharpenStrength: Float = 0.0
    @Published var stitchResolution: StitchResolution = StitchResolution(rawValue: UserDefaults.standard.integer(forKey: "orbit_res")) ?? .uhd4K {
        didSet { UserDefaults.standard.set(stitchResolution.rawValue, forKey: "orbit_res") }
    }
    /// Narrower seam blending: less double-image ghosting of moving people, slightly harder seams.
    @Published var ghostReductionEnabled: Bool = UserDefaults.standard.object(forKey: "orbit_ghost") as? Bool ?? false {
        didSet { UserDefaults.standard.set(ghostReductionEnabled, forKey: "orbit_ghost") }
    }
    @Published var gainCompensationEnabled: Bool = true
    @Published var parallaxCompensationEnabled: Bool = UserDefaults.standard.object(forKey: "orbit_parallax") as? Bool ?? true {
        didSet { UserDefaults.standard.set(parallaxCompensationEnabled, forKey: "orbit_parallax") }
    }
    /// How many stops to expose below the first shot's auto exposure, so skies don't clip.
    @Published var skyProtectionStops: Double = UserDefaults.standard.object(forKey: "orbit_skyProtect") as? Double ?? 0.7 {
        didSet { UserDefaults.standard.set(skyProtectionStops, forKey: "orbit_skyProtect") }
    }
    /// 1x mode: grab a full 12MP 4:3 frame (ARKit high-resolution capture) for every shot.
    @Published var highResShotsEnabled: Bool = UserDefaults.standard.object(forKey: "orbit_hires") as? Bool ?? true {
        didSet { UserDefaults.standard.set(highResShotsEnabled, forKey: "orbit_hires") }
    }
    @Published private(set) var captureFlashTrigger: Int = 0
    @Published private(set) var pivotDriftCentimeters: Int = 0
    @Published private(set) var isParallaxWarningActive: Bool = false

    weak var arSceneView: ARSCNView? {
        didSet {
            if lensMode == .wide1x {
                setupSceneGuideNodes(in: arSceneView?.scene)
            }
        }
    }

    weak var ultraWideSceneView: SCNView? {
        didSet {
            if lensMode == .ultraWide05x {
                configureUltraWideOverlayScene()
            }
        }
    }

    private let targetRootNode = SCNNode()
    private var targetNodes: [Int: SCNNode] = [:]
    private let sphereGuideRadius: Float = 2.4

    // 0.5x Ultra-Wide + CoreMotion state
    private let captureSessionQueue = DispatchQueue(label: "com.sphere360.ultrawide.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "com.sphere360.ultrawide.video", qos: .userInteractive)
    private let motionManager = CMMotionManager()
    private let ultraWideCameraNode = SCNNode()
    private var isUltraWideSessionConfigured: Bool = false
    private var activeUltraWideFOV: Float = 108.0

    // Protected latest motion quaternion & manual capture request flag for 0.5x mode
    private let stateLock = NSLock()
    private var latestDeviceOrientationARWorld: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var hasValidMotionAttitude: Bool = false
    private var pendingUltraWideManualCapture: Bool = false
    private var ultraWideFrameInFlight: Bool = false
    private var awaitingFirstFrame: Bool = false
    private var startGeneration: Int = 0
    private var motionHistory: [(t: Double, q: simd_quatf)] = []
    private var stitchCancelRequested: Bool = false
    private var stitchInterruptedByBackground: Bool = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var usesHighResFormat: Bool = false
    private var pendingHighResToken: UUID?
    private var activeUltraWideDevice: AVCaptureDevice?

    // Alignment & stability tracking
    private var pivotOrigin: simd_float3?
    private var previousForward: simd_float3?
    private var previousFrameTimestamp: TimeInterval = 0
    private var steadyDuration: TimeInterval = 0
    private var activeTargetIndex: Int?
    private var lastCaptureTimestamp: TimeInterval = 0
    private var isCapturingFrame: Bool = false

    private let alignmentThresholdDegrees: Float = 6.5
    private let requiredSteadySeconds: TimeInterval = 0.12
    private let maxAngularVelocityDegPerSec: Float = 24.0
    private let captureCooldownSeconds: TimeInterval = 0.25

    private let feedbackGenerator = UIImpactFeedbackGenerator(style: .medium)
    private let completionFeedback = UINotificationFeedbackGenerator()
    private var autoStitchFired = false

    /// Starts stitching on its own once every dot has been captured.
    @Published var autoStitchWhenComplete: Bool = UserDefaults.standard.object(forKey: "orbit_autoStitch") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoStitchWhenComplete, forKey: "orbit_autoStitch") }
    }
    private let stitcher = MetalStitcher()
    private var lockCancellable: AnyCancellable?

    var capturedTargetCount: Int {
        targets.filter { $0.isCaptured }.count
    }

    var totalTargetCount: Int {
        targets.count
    }

    var isSphereComplete: Bool {
        !targets.isEmpty && capturedTargetCount == totalTargetCount
    }

    var completionFraction: Double {
        guard !targets.isEmpty else { return 0 }
        return Double(capturedTargetCount) / Double(targets.count)
    }

    override init() {
        super.init()
        targets = Self.generateSphericalTargets(for: .wide1x)
        session.delegate = self
        lockCancellable = lockController.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    /// Generates evenly-spaced spherical target directions:
    /// - 1x Wide: 26 targets (10 horizon + 7 upper + 7 lower + zenith + nadir)
    /// - 0.5x Ultra-Wide: 12 targets (6 horizon + 3 upper + 3 lower — full 360° in ~6 seconds!)
    private static func generateSphericalTargets(for mode: LensMode) -> [SphereTarget] {
        var result: [SphereTarget] = []
        var nextID = 0

        func addRing(pitchDegrees: Float, count: Int, yawOffsetDegrees: Float = 0) {
            let pitch = pitchDegrees * .pi / 180.0
            let cosPitch = cos(pitch)
            let sinPitch = sin(pitch)

            for i in 0..<count {
                let yawDeg = yawOffsetDegrees + (360.0 / Float(count)) * Float(i)
                let yaw = yawDeg * .pi / 180.0
                let dir = simd_normalize(simd_float3(
                    cosPitch * sin(yaw),
                    sinPitch,
                    -cosPitch * cos(yaw)
                ))
                result.append(SphereTarget(id: nextID, direction: dir, isCaptured: false))
                nextID += 1
            }
        }

        switch mode {
        case .wide1x:
            addRing(pitchDegrees: 0, count: 10, yawOffsetDegrees: 0)
            addRing(pitchDegrees: 42, count: 7, yawOffsetDegrees: 25)
            addRing(pitchDegrees: -42, count: 7, yawOffsetDegrees: 25)
            addRing(pitchDegrees: 82, count: 1, yawOffsetDegrees: 0)
            addRing(pitchDegrees: -82, count: 1, yawOffsetDegrees: 0)
        case .ultraWide05x:
            // 0.5x lens covers ~94° × 112° in portrait: 6 horizon + 3 @ +55° + 3 @ -55° covers full 360°×180°
            addRing(pitchDegrees: 0, count: 6, yawOffsetDegrees: 0)
            addRing(pitchDegrees: 55, count: 3, yawOffsetDegrees: 30)
            addRing(pitchDegrees: -55, count: 3, yawOffsetDegrees: 30)
        }

        return result
    }

    // MARK: - Session Lifecycle & Lens Switching

    func switchLensMode(_ newMode: LensMode) {
        guard newMode != lensMode else { return }
        if newMode == .ultraWide05x && !isUltraWideAvailable {
            errorMessage = "0.5x Ultra-Wide camera is not available on this device."
            return
        }

        pauseSession()
        lockController.unlockAllParameters()   // releases the lock on the lens we are leaving
        lensMode = newMode
        lockController.setActiveLens(isUltraWide: newMode == .ultraWide05x)

        clearCaptureStateOnly()
        targets = Self.generateSphericalTargets(for: newMode)
        lockController.unlockAllParameters()

        if newMode == .wide1x {
            setupSceneGuideNodes(in: arSceneView?.scene)
        } else {
            configureUltraWideOverlayScene()
        }

        startSession()
    }

    func startSession() {
        feedbackGenerator.prepare()

        startGeneration += 1
        let generation = startGeneration
        isCameraStarting = true
        stateLock.lock()
        awaitingFirstFrame = true
        stateLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self, self.startGeneration == generation else { return }
            self.isCameraStarting = false   // never leave the spinner up forever
        }

        if lensMode == .wide1x {
            stopUltraWideSession { [weak self] in
                DispatchQueue.main.async {
                    self?.startARSession()
                }
            }
        } else {
            session.pause()
            startUltraWideSession()
        }
    }

    func pauseSession() {
        session.pause()
        stopUltraWideSession(completion: nil)
    }

    func resetCapture() {
        clearCaptureStateOnly()

        for i in targets.indices {
            targets[i].isCaptured = false
            updateTargetNodeAppearance(id: targets[i].id, isCaptured: false, isHighlighted: false)
        }

        lockController.unlockAllParameters()
        startSession()
    }

    private func clearCaptureStateOnly() {
        pendingHighResToken = nil
        isCapturingFrame = false
        autoStitchFired = false
        capturedTiles.removeAll()
        stitchedImage = nil
        isPresentingViewer = false
        errorMessage = nil
        pivotOrigin = nil
        pivotDriftCentimeters = 0
        isParallaxWarningActive = false
        steadyDuration = 0
        activeTargetIndex = nil
        alignmentProgress = 0
        isAlignedWithTarget = false
        showDirectionArrow = false
        previousForward = nil
        previousFrameTimestamp = 0
    }

    private func startARSession() {
        guard ARWorldTrackingConfiguration.isSupported else {
            errorMessage = "ARKit World Tracking is not supported on this device."
            return
        }

        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        config.isLightEstimationEnabled = false
        config.planeDetection = []
        config.environmentTexturing = .none

        // 4:3 gives the widest field of view in portrait (about 53 degrees instead of 41 for 16:9),
        // which is what the dot spacing assumes. The format ARKit recommends for high-resolution
        // capture is 4:3 and lets every shot be a full 12MP frame.
        usesHighResFormat = false
        if let recommended = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = recommended
            usesHighResFormat = true
        } else {
            var bestFormat: ARConfiguration.VideoFormat?
            var bestPixels: CGFloat = 0
            var bestIsFourThree = false
            for f in ARWorldTrackingConfiguration.supportedVideoFormats where f.captureDevicePosition == .back {
                let w = f.imageResolution.width
                let h = f.imageResolution.height
                let px = w * h
                let fourThree = abs(w / h - 4.0 / 3.0) < 0.05
                if (fourThree && !bestIsFourThree) || (fourThree == bestIsFourThree && px > bestPixels) {
                    bestPixels = px
                    bestFormat = f
                    bestIsFourThree = fourThree
                }
            }
            if let bestFormat {
                config.videoFormat = bestFormat
            }
        }

        trackingStateText = "Initializing AR..."
        session.run(config, options: [.resetTracking, .removeExistingAnchors])

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.lockController.prepareDeviceForPanorama()
        }
    }

    private func startUltraWideSession() {
        trackingStateText = "0.5x Gyro Ready"
        startMotionUpdates()
        startUltraWideRunning(attempt: 0)
    }

    /// ARKit can hold the camera for a moment after pause(), which leaves the ultra-wide session
    /// interrupted (a black preview). Wait for the handoff, then verify and retry if needed.
    private func startUltraWideRunning(attempt: Int) {
        let delay: Double = attempt == 0 ? 0.4 : 0.7
        captureSessionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let stillUltraWide = DispatchQueue.main.sync { self.lensMode == .ultraWide05x }
            guard stillUltraWide else { return }

            if !self.isUltraWideSessionConfigured {
                self.configureUltraWideCaptureSessionOnQueue()
            }
            if !self.ultraWideCaptureSession.isRunning {
                self.ultraWideCaptureSession.startRunning()
            }
            if attempt == 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.lockController.prepareDeviceForPanorama()
                }
            }

            self.captureSessionQueue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                let still = DispatchQueue.main.sync { self.lensMode == .ultraWide05x }
                guard still, attempt < 3 else { return }
                if !self.ultraWideCaptureSession.isRunning || self.ultraWideCaptureSession.isInterrupted {
                    if self.ultraWideCaptureSession.isRunning {
                        self.ultraWideCaptureSession.stopRunning()
                    }
                    self.startUltraWideRunning(attempt: attempt + 1)
                }
            }
        }
    }

    private func stopUltraWideSession(completion: (() -> Void)?) {
        motionManager.stopDeviceMotionUpdates()
        stateLock.lock()
        hasValidMotionAttitude = false
        pendingUltraWideManualCapture = false
        motionHistory.removeAll()
        stateLock.unlock()

        captureSessionQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            if self.ultraWideCaptureSession.isRunning {
                self.ultraWideCaptureSession.stopRunning()
            }
            completion?()
        }
    }

    private func configureUltraWideCaptureSessionOnQueue() {
        guard let device = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) else {
            DispatchQueue.main.async {
                self.errorMessage = "0.5x Ultra-Wide camera unavailable."
            }
            return
        }

        ultraWideCaptureSession.beginConfiguration()
        defer { ultraWideCaptureSession.commitConfiguration() }

        ultraWideCaptureSession.sessionPreset = .inputPriority

        // Remove existing inputs/outputs if reconfiguring
        for input in ultraWideCaptureSession.inputs {
            ultraWideCaptureSession.removeInput(input)
        }
        for output in ultraWideCaptureSession.outputs {
            ultraWideCaptureSession.removeOutput(output)
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard ultraWideCaptureSession.canAddInput(input) else { return }
            ultraWideCaptureSession.addInput(input)

            // Choose highest-resolution 4:3 format (up to 4032x3024 12MP!) for sharp 0.5x tiles
            try device.lockForConfiguration()
            let candidateFormats = device.formats.filter { fmt in
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                guard dims.width > 0 && dims.height > 0 else { return false }
                let aspect = Double(dims.width) / Double(dims.height)
                let supports30fps = fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 24.0 }
                return abs(aspect - (4.0 / 3.0)) < 0.05 && supports30fps
            }
            if let bestFormat = candidateFormats.max(by: { a, b in
                let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                return (Int(da.width) * Int(da.height)) < (Int(db.width) * Int(db.height))
            }) {
                device.activeFormat = bestFormat
            }
            if device.activeFormat.isVideoHDRSupported {
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = false
            }
            if device.activeFormat.isGlobalToneMappingSupported {
                device.isGlobalToneMappingEnabled = false
            }
            if device.isGeometricDistortionCorrectionSupported {
                device.isGeometricDistortionCorrectionEnabled = true
            }
            let fov = device.activeFormat.videoFieldOfView
            device.unlockForConfiguration()

            self.activeUltraWideDevice = device
            self.activeUltraWideFOV = (fov > 50 && fov < 130) ? fov : 108.0

            let videoOutput = AVCaptureVideoDataOutput()
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)

            guard ultraWideCaptureSession.canAddOutput(videoOutput) else { return }
            ultraWideCaptureSession.addOutput(videoOutput)

            if let conn = videoOutput.connection(with: .video), conn.isCameraIntrinsicMatrixDeliverySupported {
                conn.isCameraIntrinsicMatrixDeliveryEnabled = true
            }

            isUltraWideSessionConfigured = true

            DispatchQueue.main.async {
                self.ultraWideCameraNode.camera?.fieldOfView = CGFloat(min(116.0, max(75.0, self.activeUltraWideFOV)))
            }
        } catch {
            DispatchQueue.main.async {
                self.errorMessage = "0.5x setup failed: \(error.localizedDescription)"
            }
        }
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else {
            errorMessage = "Device gyroscope is unavailable for 0.5x mode."
            return
        }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, let q = motion?.attitude.quaternion else { return }
            let qWorld = simd_quatf(angle: -.pi / 2.0, axis: SIMD3<Float>(1, 0, 0))
            let qDevice = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
            let devToARWorld = qWorld * qDevice

            self.stateLock.lock()
            self.latestDeviceOrientationARWorld = devToARWorld
            self.hasValidMotionAttitude = true
            if let stamp = motion?.timestamp {
                self.motionHistory.append((stamp, devToARWorld))
                if self.motionHistory.count > 90 {
                    self.motionHistory.removeFirst(self.motionHistory.count - 90)
                }
            }
            self.stateLock.unlock()

            // Drive the transparent 3D dot overlay camera directly at 60Hz
            self.ultraWideCameraNode.simdOrientation = devToARWorld
        }
    }

    // MARK: - User Actions

    /// Removes the most recently captured tile and re-enables its guide target dot if applicable.
    func undoLastCapture() {
        guard let removed = capturedTiles.popLast() else { return }
        autoStitchFired = false
        if let targetIdx = removed.targetIndex, targetIdx < targets.count {
            let stillCovered = capturedTiles.contains { $0.targetIndex == targetIdx }
            if !stillCovered {
                targets[targetIdx].isCaptured = false
                updateTargetNodeAppearance(id: targets[targetIdx].id, isCaptured: false, isHighlighted: false)
            }
        }
        if capturedTiles.isEmpty {
            pivotOrigin = nil
            pivotDriftCentimeters = 0
            isParallaxWarningActive = false
            lockController.unlockAllParameters()
        }
        feedbackGenerator.impactOccurred()
    }

    /// Manually captures the current frame in either 1x ARKit or 0.5x Ultra-Wide mode.
    func manualCapture() {
        guard !isStitching, !isPresentingViewer, !captureSuspended else { return }
        if lensMode == .wide1x {
            guard let frame = session.currentFrame else { return }
            let forward = cameraForwardVector(from: frame.camera.transform)
            let matchingIndex = nearestUncapturedTarget(to: forward, withinDegrees: 18.0)?.index
            captureARFrame(frame, targetIndex: matchingIndex)
        } else {
            stateLock.lock()
            pendingUltraWideManualCapture = true
            stateLock.unlock()
        }
    }

    /// iOS kills apps that submit GPU work from the background, so a stitch in progress is stopped
    /// cleanly (shots are kept) when the app leaves the screen.
    func appDidEnterBackground() {
        guard isStitching else { return }
        stitchInterruptedByBackground = true
        cancelStitch()
        if backgroundTaskID == .invalid {
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "orbit.cancelStitch") { [weak self] in
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    func cancelStitch() {
        stateLock.lock()
        stitchCancelRequested = true
        stateLock.unlock()
        stitchStatusMessage = "Cancelling..."
    }

    /// Runs the Metal Soft-Voronoi multi-band pyramid stitcher on all captured tiles.
    func stitchPanorama() {
        guard !isStitching else { return }
        guard capturedTiles.count >= 1 else {
            errorMessage = "Capture at least 1 tile before stitching."
            return
        }
        guard let stitcher = stitcher else {
            errorMessage = "Metal GPU device is unavailable."
            return
        }

        let tilesSnapshot = capturedTiles
        let vig = vignetteStrength
        let sharp = sharpenStrength
        var res = stitchResolution
        let gainComp = gainCompensationEnabled
        let parallax = parallaxCompensationEnabled
        let seamStart: Float = ghostReductionEnabled ? 0.96 : 0.84

        var thermalNote = ""
        let thermal = ProcessInfo.processInfo.thermalState
        if (thermal == .serious || thermal == .critical) && res == .uhd6K {
            res = .uhd4K
            thermalNote = " (iPhone is hot, using 4K)"
        }

        // Rough GPU/CPU memory the stitch needs; step down from 6K or stop instead of being killed.
        var memoryNote = ""
        let available = Int(os_proc_available_memory())
        if available > 0 {
            func bytesNeeded(_ r: StitchResolution) -> Int { r.width * r.height * 44 + 80_000_000 }
            if available < bytesNeeded(res) {
                if res == .uhd6K && available >= bytesNeeded(.uhd4K) {
                    res = .uhd4K
                    memoryNote = " (low memory, using 4K)"
                } else {
                    errorMessage = "Not enough free memory to stitch. Close other apps or undo a few shots, then try again."
                    return
                }
            }
        }
        stateLock.lock()
        stitchCancelRequested = false
        stateLock.unlock()
        stitchInterruptedByBackground = false

        isStitching = true
        stitchProgress = 0.0
        stitchStatusMessage = "Preparing \(tilesSnapshot.count) tiles for \(res.label) stitch\(memoryNote)\(thermalNote)..."
        errorMessage = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = stitcher.stitch(
                tiles: tilesSnapshot,
                outputWidth: res.width,
                outputHeight: res.height,
                vignetteStrength: vig,
                sharpenStrength: sharp,
                enableGainCompensation: gainComp,
                enableParallax: parallax,
                seamStart: seamStart,
                shouldCancel: { [weak self] in
                    guard let self else { return true }
                    self.stateLock.lock()
                    defer { self.stateLock.unlock() }
                    return self.stitchCancelRequested
                },
                progressHandler: { progress, message in
                    DispatchQueue.main.async {
                        self.stitchProgress = progress
                        self.stitchStatusMessage = message
                    }
                }
            )

            // Save to the gallery before the viewer opens, so a finished 360 is never lost.
            var savedItem: GalleryItem?
            if case .success(let image) = result {
                savedItem = GalleryStore.shared.addSync(image)
            }

            DispatchQueue.main.async {
                self.isStitching = false
                self.endBackgroundTask()
                switch result {
                case .success(let image):
                    self.stitchProgress = 1.0
                    self.stitchStatusMessage = "Stitch complete!"
                    self.stitchedImage = image
                    self.stitchedGalleryItem = savedItem
                    GalleryStore.shared.reload()
                    if savedItem == nil {
                        self.errorMessage = "Stitched, but couldn't save to the gallery (is the iPhone storage full?). Tap Save in the viewer to keep it in Photos."
                    }
                    self.isPresentingViewer = true
                case .failure(let error):
                    if case MetalStitcherError.cancelled = error {
                        self.stitchStatusMessage = ""
                        if self.stitchInterruptedByBackground {
                            self.stitchInterruptedByBackground = false
                            self.errorMessage = "Stitching was paused because Orbit left the screen. Your shots are kept. Tap Stitch to run it again."
                        }
                    } else {
                        self.errorMessage = "Stitching failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: - SceneKit 3D Guide Dots

    private func configureUltraWideOverlayScene() {
        guard let scnView = ultraWideSceneView else { return }
        let scene = SCNScene()
        scnView.scene = scene

        let cam = SCNCamera()
        cam.fieldOfView = CGFloat(min(116.0, max(75.0, activeUltraWideFOV)))
        cam.zNear = 0.05
        cam.zFar = 50.0
        ultraWideCameraNode.camera = cam
        ultraWideCameraNode.position = SCNVector3Zero
        scene.rootNode.addChildNode(ultraWideCameraNode)
        scnView.pointOfView = ultraWideCameraNode

        targetRootNode.position = SCNVector3Zero
        setupSceneGuideNodes(in: scene)
    }

    private func setupSceneGuideNodes(in scene: SCNScene?) {
        guard let scene else { return }
        targetRootNode.removeFromParentNode()
        targetRootNode.childNodes.forEach { $0.removeFromParentNode() }
        targetNodes.removeAll()

        let dotRadius: CGFloat = (lensMode == .ultraWide05x) ? 0.115 : 0.075
        let ringRadius: CGFloat = (lensMode == .ultraWide05x) ? 0.165 : 0.11

        for target in targets {
            let sphere = SCNSphere(radius: dotRadius)
            sphere.segmentCount = 20
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = target.isCaptured
                ? UIColor.systemGreen.withAlphaComponent(0.55)
                : UIColor.systemCyan.withAlphaComponent(0.92)
            sphere.materials = [material]

            let node = SCNNode(geometry: sphere)
            let pos = target.direction * sphereGuideRadius
            node.position = SCNVector3(pos.x, pos.y, pos.z)

            let ring = SCNTorus(ringRadius: ringRadius, pipeRadius: 0.01)
            let ringMat = SCNMaterial()
            ringMat.lightingModel = .constant
            ringMat.diffuse.contents = UIColor.white.withAlphaComponent(0.78)
            ring.materials = [ringMat]
            let ringNode = SCNNode(geometry: ring)
            ringNode.name = "halo"
            ringNode.eulerAngles.x = .pi / 2
            node.addChildNode(ringNode)
            node.look(at: SCNVector3(0, 0, 0))

            targetRootNode.addChildNode(node)
            targetNodes[target.id] = node
        }

        scene.rootNode.addChildNode(targetRootNode)
    }

    private func updateTargetNodeAppearance(id: Int, isCaptured: Bool, isHighlighted: Bool) {
        guard let node = targetNodes[id], let mat = node.geometry?.firstMaterial else { return }
        if isCaptured {
            mat.diffuse.contents = UIColor.systemGreen.withAlphaComponent(0.50)
            node.scale = SCNVector3(0.65, 0.65, 0.65)
            node.childNode(withName: "halo", recursively: false)?.isHidden = true
        } else if isHighlighted {
            mat.diffuse.contents = UIColor.systemYellow
            node.scale = SCNVector3(1.25, 1.25, 1.25)
            node.childNode(withName: "halo", recursively: false)?.isHidden = false
        } else {
            mat.diffuse.contents = UIColor.systemCyan.withAlphaComponent(0.92)
            node.scale = SCNVector3(1.0, 1.0, 1.0)
            node.childNode(withName: "halo", recursively: false)?.isHidden = false
        }
    }

    // MARK: - 1x ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard lensMode == .wide1x else { return }
        if isCameraStarting { isCameraStarting = false }

        if lockController.isLocked {
            lockController.enforceLockIfDrifted()
        }

        let transform = frame.camera.transform
        let camPos = simd_float3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        let forward = cameraForwardVector(from: transform)

        targetRootNode.position = SCNVector3(camPos.x, camPos.y, camPos.z)

        if let origin = pivotOrigin {
            let driftCM = Int(round(simd_distance(camPos, origin) * 100.0))
            let warn = driftCM >= 14
            if driftCM != pivotDriftCentimeters || warn != isParallaxWarningActive {
                DispatchQueue.main.async {
                    self.pivotDriftCentimeters = driftCM
                    self.isParallaxWarningActive = warn
                }
            }
        }

        let stateDescription = describeTrackingState(frame.camera.trackingState)
        if stateDescription != trackingStateText {
            DispatchQueue.main.async {
                self.trackingStateText = stateDescription
            }
        }

        processAlignmentAndAutoCapture(
            forward: forward,
            timestamp: frame.timestamp,
            arrowProvider: { targetDir, angleDeg in
                self.computeARScreenDirectionArrow(
                    camera: frame.camera,
                    camPos: camPos,
                    targetDir: targetDir,
                    angleDegrees: angleDeg
                )
            },
            onAutoCapture: { targetIdx in
                self.captureARFrame(frame, targetIndex: targetIdx)
            }
        )
    }

    func sessionWasInterrupted(_ session: ARSession) {
        DispatchQueue.main.async {
            if !self.capturedTiles.isEmpty {
                self.errorMessage = "Tracking was interrupted. If new shots don't line up, reset and start again."
            }
        }
    }

    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        true
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        if lockController.isLocked {
            lockController.enforceLockIfDrifted(force: true)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.errorMessage = "ARSession error: \(error.localizedDescription)"
        }
    }

    // MARK: - 0.5x AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        stateLock.lock()
        let isFirstFrame = awaitingFirstFrame
        awaitingFirstFrame = false
        stateLock.unlock()
        if isFirstFrame {
            DispatchQueue.main.async { [weak self] in self?.isCameraStarting = false }
        }

        stateLock.lock()
        if ultraWideFrameInFlight || !hasValidMotionAttitude {
            stateLock.unlock()
            return
        }
        ultraWideFrameInFlight = true
        // The camera pipeline delivers frames 30-60 ms late; use the gyro orientation from the
        // moment the frame was captured, not the latest one (that is ~1 degree off at 20 deg/s).
        let framePTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let devToARWorld = orientation(atTime: framePTS)
        let manualRequested = pendingUltraWideManualCapture
        pendingUltraWideManualCapture = false
        stateLock.unlock()

        // Targets, tiles and alignment state all live on the main thread, so frames are handled
        // there. Only one frame is in flight at a time and the rest are dropped.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.ultraWideFrameInFlight = false
                self.stateLock.unlock()
            }
            guard self.lensMode == .ultraWide05x else { return }

            if self.lockController.isLocked {
                self.lockController.enforceLockIfDrifted()
            }

            // Camera sensor space -> Device space is -90 degrees around +Z (matches native iPhone back camera orientation)
            let qCamToDevice = simd_quatf(angle: -.pi / 2.0, axis: SIMD3<Float>(0, 0, 1))
            let qCamToARWorld = devToARWorld * qCamToDevice
            let cameraTransform = simd_float4x4(qCamToARWorld)
            let forward = self.cameraForwardVector(from: cameraTransform)

            let timestamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))

            if manualRequested {
                let matchingIndex = self.nearestUncapturedTarget(to: forward, withinDegrees: 24.0)?.index
                self.captureUltraWideSampleBuffer(sampleBuffer, cameraTransform: cameraTransform, targetIndex: matchingIndex)
                return
            }

            self.processAlignmentAndAutoCapture(
                forward: forward,
                timestamp: timestamp,
                arrowProvider: { targetDir, angleDeg in
                    self.computeGyroScreenDirectionArrow(
                        devToARWorld: devToARWorld,
                        targetDir: targetDir,
                        angleDegrees: angleDeg
                    )
                },
                onAutoCapture: { targetIdx in
                    self.captureUltraWideSampleBuffer(sampleBuffer, cameraTransform: cameraTransform, targetIndex: targetIdx)
                }
            )
        }
    }

    /// Gyro orientation interpolated to a frame timestamp. Caller must hold `stateLock`.
    private func orientation(atTime t: Double) -> simd_quatf {
        guard let first = motionHistory.first, let last = motionHistory.last else {
            return latestDeviceOrientationARWorld
        }
        // Different clocks or stale data: fall back to the newest sample.
        if t >= last.t || abs(t - last.t) > 0.5 { return last.q }
        if t <= first.t { return first.q }
        var lo = 0
        var hi = motionHistory.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if motionHistory[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = motionHistory[lo]
        let b = motionHistory[hi]
        let f = Float((t - a.t) / max(1e-6, b.t - a.t))
        return simd_slerp(a.q, b.q, f)
    }

    // MARK: - Shared Alignment & Auto-Capture Engine

    private func processAlignmentAndAutoCapture(
        forward: simd_float3,
        timestamp now: TimeInterval,
        arrowProvider: (simd_float3, Float) -> (show: Bool, angleRadians: Float),
        onAutoCapture: (Int) -> Void
    ) {
        var frameDelta: TimeInterval = 1.0 / 30.0
        var angularVelocityDeg: Float = 0
        if let prevFwd = previousForward, previousFrameTimestamp > 0 {
            frameDelta = max(0.001, min(0.1, now - previousFrameTimestamp))
            let dotVal = max(-1.0, min(1.0, simd_dot(prevFwd, forward)))
            let deltaDeg = acos(dotVal) * 180.0 / .pi
            angularVelocityDeg = deltaDeg / Float(frameDelta)
        }
        previousForward = forward
        previousFrameTimestamp = now

        guard let nearest = nearestUncapturedTarget(to: forward, withinDegrees: 180.0) else {
            DispatchQueue.main.async {
                self.isAlignedWithTarget = false
                self.alignmentProgress = 0
                self.nearestTargetAngleDegrees = 180
                self.showDirectionArrow = false
            }
            return
        }

        let nearestDir = targets[nearest.index].direction
        let arrowInfo = arrowProvider(nearestDir, nearest.angleDegrees)

        let threshold = (lensMode == .ultraWide05x) ? 8.5 : alignmentThresholdDegrees
        let isWithinThreshold = nearest.angleDegrees <= threshold
        // Allow roughly 0.06 degrees of motion during the exposure (about 3 px of blur at 12MP):
        // fast in daylight, much slower in dim light.
        let exposureSeconds = max(1e-4, lockController.currentExposureValues().duration)
        let blurLimitDegPerSec = Float(min(Double(maxAngularVelocityDegPerSec), max(5.0, 0.06 / exposureSeconds)))
        let isSteady = angularVelocityDeg <= blurLimitDegPerSec

        if isWithinThreshold && isSteady && autoCaptureEnabled && !isStitching && !isPresentingViewer && !captureSuspended && !isCapturingFrame
            && capturedTiles.count < targets.count + 12 {
            if activeTargetIndex != nearest.index {
                if let prev = activeTargetIndex, prev < targets.count {
                    updateTargetNodeAppearance(id: targets[prev].id, isCaptured: targets[prev].isCaptured, isHighlighted: false)
                }
                activeTargetIndex = nearest.index
                steadyDuration = 0
                updateTargetNodeAppearance(id: targets[nearest.index].id, isCaptured: false, isHighlighted: true)
            } else {
                steadyDuration += frameDelta
            }

            let progress = Float(min(1.0, steadyDuration / requiredSteadySeconds))
            DispatchQueue.main.async {
                self.isAlignedWithTarget = true
                self.alignmentProgress = progress
                self.nearestTargetAngleDegrees = nearest.angleDegrees
                self.showDirectionArrow = false
            }

            if steadyDuration >= requiredSteadySeconds && (now - lastCaptureTimestamp) >= captureCooldownSeconds {
                lastCaptureTimestamp = now
                steadyDuration = 0
                onAutoCapture(nearest.index)
            }
        } else {
            if let prev = activeTargetIndex, prev < targets.count {
                updateTargetNodeAppearance(id: targets[prev].id, isCaptured: targets[prev].isCaptured, isHighlighted: false)
                activeTargetIndex = nil
            }
            steadyDuration = 0
            DispatchQueue.main.async {
                self.isAlignedWithTarget = isWithinThreshold
                self.alignmentProgress = 0
                self.nearestTargetAngleDegrees = nearest.angleDegrees
                self.showDirectionArrow = arrowInfo.show
                self.targetDirectionAngleRadians = arrowInfo.angleRadians
            }
        }
    }

    // MARK: - Frame Capture

    /// Each tile is a full 12MP YUV copy (about 18 MB). Cap extra shots so a long session can't run the iPhone out of memory.
    private var tileLimitReached: Bool {
        if capturedTiles.count >= targets.count + 12 {
            DispatchQueue.main.async {
                if self.errorMessage == nil { self.errorMessage = "Shot limit reached. Tap Stitch, or undo a shot." }
            }
            return true
        }
        return false
    }

    private func captureARFrame(_ frame: ARFrame, targetIndex: Int?) {
        guard !isCapturingFrame, !tileLimitReached else { return }
        isCapturingFrame = true

        if !lockController.isLocked {
            // The frame in hand was exposed before the lock, so wait for the locked exposure to
            // take effect and grab a fresh one. Otherwise shot #1 would be brighter than the rest.
            lockController.lockAllParametersSync()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                guard self.lensMode == .wide1x, let fresh = self.session.currentFrame else {
                    self.isCapturingFrame = false
                    return
                }
                self.continueARCapture(fresh, targetIndex: targetIndex)
            }
            return
        }

        lockController.enforceLockIfDrifted(force: true)
        continueARCapture(frame, targetIndex: targetIndex)
    }

    private func continueARCapture(_ frame: ARFrame, targetIndex: Int?) {
        if pivotOrigin == nil {
            let t = frame.camera.transform.columns.3
            pivotOrigin = simd_float3(t.x, t.y, t.z)
        }

        let depth = estimateSceneDepth(from: frame)

        guard highResShotsEnabled, usesHighResFormat else {
            finishARCapture(frame, targetIndex: targetIndex, sceneDepth: depth)
            return
        }

        // Ask ARKit for a full 12MP frame; fall back to the live frame if it fails or is slow.
        let token = UUID()
        pendingHighResToken = token
        session.captureHighResolutionFrame { [weak self] hiRes, _ in
            DispatchQueue.main.async {
                guard let self, self.pendingHighResToken == token else { return }
                self.pendingHighResToken = nil
                self.finishARCapture(hiRes ?? frame, targetIndex: targetIndex, sceneDepth: depth)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.pendingHighResToken == token else { return }
            self.pendingHighResToken = nil
            self.finishARCapture(frame, targetIndex: targetIndex, sceneDepth: depth)
        }
    }

    private func finishARCapture(_ frame: ARFrame, targetIndex: Int?, sceneDepth: Float) {
        guard lensMode == .wide1x else {
            isCapturingFrame = false
            return
        }
        guard var tile = copyPixelBufferToTile(
            pixelBuffer: frame.capturedImage,
            transform: frame.camera.transform,
            intrinsics: frame.camera.intrinsics,
            targetIndex: targetIndex
        ) else {
            isCapturingFrame = false
            return
        }
        tile.sceneDepth = sceneDepth
        commitCapturedTile(tile, targetIndex: targetIndex)
    }

    /// Rough distance to the surroundings from ARKit's sparse feature points. Ground points are
    /// ignored (the stitcher handles the ground separately) and a high percentile is used so that
    /// a wrong guess errs towards "far", which means less correction rather than wrong correction.
    private func estimateSceneDepth(from frame: ARFrame) -> Float {
        let t = frame.camera.transform.columns.3
        let cam = simd_float3(t.x, t.y, t.z)
        guard let points = frame.rawFeaturePoints?.points else { return 10.0 }
        var distances: [Float] = []
        distances.reserveCapacity(points.count)
        for p in points where p.y > cam.y - 0.6 {
            let d = simd_distance(p, cam)
            if d > 0.5 { distances.append(d) }
        }
        guard distances.count >= 20 else { return 10.0 }
        distances.sort()
        // Median-ish: indoors the walls are close, so a far guess would over-correct.
        let value = distances[Int(Float(distances.count) * 0.5)]
        return min(40.0, max(1.0, value))
    }

    private func captureUltraWideSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        cameraTransform: simd_float4x4,
        targetIndex: Int?
    ) {
        guard !isCapturingFrame, !tileLimitReached else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        isCapturingFrame = true

        if !lockController.isLocked {
            // Lock now, then re-request the shot once the locked exposure has settled.
            lockController.lockAllParametersSync()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.isCapturingFrame = false
                self.stateLock.lock()
                self.pendingUltraWideManualCapture = true
                self.stateLock.unlock()
            }
            return
        }
        lockController.enforceLockIfDrifted(force: true)

        // Read hardware-delivered per-frame intrinsics when available; fall back to exact FOV geometry
        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let intrinsics = extractIntrinsics(from: sampleBuffer, width: yWidth, height: yHeight)

        guard let copiedTile = copyPixelBufferToTile(
            pixelBuffer: pixelBuffer,
            transform: cameraTransform,
            intrinsics: intrinsics,
            targetIndex: targetIndex
        ) else {
            isCapturingFrame = false
            return
        }

        commitCapturedTile(copiedTile, targetIndex: targetIndex)
    }

    private func extractIntrinsics(from sampleBuffer: CMSampleBuffer, width: Int, height: Int) -> simd_float3x3 {
        if let rawAttachment = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
            attachmentModeOut: nil
        ) as? Data, rawAttachment.count == MemoryLayout<simd_float3x3>.size {
            let mat = rawAttachment.withUnsafeBytes { $0.load(as: simd_float3x3.self) }
            if mat.columns.0.x > 10 && mat.columns.1.y > 10 {
                return mat
            }
        }

        let fovDeg = activeUltraWideDevice?.activeFormat.videoFieldOfView ?? activeUltraWideFOV
        let hfovRad = max(40.0, min(130.0, fovDeg)) * .pi / 180.0
        let fx = (Float(width) * 0.5) / tan(hfovRad * 0.5)
        let fy = fx
        let cx = Float(width) * 0.5
        let cy = Float(height) * 0.5

        return simd_float3x3(
            SIMD3<Float>(fx, 0, 0),
            SIMD3<Float>(0, fy, 0),
            SIMD3<Float>(cx, cy, 1)
        )
    }

    private func commitCapturedTile(_ tile: CapturedTile, targetIndex: Int?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.capturedTiles.append(tile)
            if let idx = targetIndex, idx < self.targets.count {
                self.targets[idx].isCaptured = true
                self.updateTargetNodeAppearance(id: self.targets[idx].id, isCaptured: true, isHighlighted: false)
            }
            self.activeTargetIndex = nil
            self.alignmentProgress = 0
            self.captureFlashTrigger += 1
            if self.isSphereComplete {
                self.completionFeedback.notificationOccurred(.success)
                if self.autoStitchWhenComplete && !self.autoStitchFired {
                    self.autoStitchFired = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        if self.isSphereComplete && !self.isStitching { self.stitchPanorama() }
                    }
                }
            } else {
                self.feedbackGenerator.impactOccurred()
            }
            self.isCapturingFrame = false
        }
    }

    private func copyPixelBufferToTile(
        pixelBuffer: CVPixelBuffer,
        transform: simd_float4x4,
        intrinsics: simd_float3x3,
        targetIndex: Int?
    ) -> CapturedTile? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let cbcrBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return nil
        }

        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)

        let cbcrWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let cbcrHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        let cbcrBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        let yData = Data(bytes: yBase, count: yBytesPerRow * yHeight)
        let cbcrData = Data(bytes: cbcrBase, count: cbcrBytesPerRow * cbcrHeight)

        let exp = lockController.currentExposureValues()

        return CapturedTile(
            yPlaneData: yData,
            cbcrPlaneData: cbcrData,
            yWidth: yWidth,
            yHeight: yHeight,
            yBytesPerRow: yBytesPerRow,
            cbcrWidth: cbcrWidth,
            cbcrHeight: cbcrHeight,
            cbcrBytesPerRow: cbcrBytesPerRow,
            cameraTransform: transform,
            intrinsics: intrinsics,
            iso: exp.iso,
            exposureDuration: exp.duration,
            targetIndex: targetIndex
        )
    }

    // MARK: - Math Helpers

    private func computeARScreenDirectionArrow(
        camera: ARCamera,
        camPos: simd_float3,
        targetDir: simd_float3,
        angleDegrees: Float
    ) -> (show: Bool, angleRadians: Float) {
        guard angleDegrees > 13.0 else { return (false, 0) }
        let viewport = CGSize(width: 400, height: 800)
        let worldPt = camPos + targetDir * 2.0
        let projected = camera.projectPoint(worldPt, orientation: .portrait, viewportSize: viewport)

        let camForward = cameraForwardVector(from: camera.transform)
        let isBehind = simd_dot(camForward, targetDir) < 0

        var dx = Float(projected.x - viewport.width * 0.5)
        var dy = Float(projected.y - viewport.height * 0.5)
        if isBehind {
            dx = -dx
            dy = -dy
        }

        if abs(dx) < 1e-4 && abs(dy) < 1e-4 { return (false, 0) }
        return (true, atan2(dy, dx))
    }

    private func computeGyroScreenDirectionArrow(
        devToARWorld: simd_quatf,
        targetDir: simd_float3,
        angleDegrees: Float
    ) -> (show: Bool, angleRadians: Float) {
        guard angleDegrees > 15.0 else { return (false, 0) }
        // Transform target direction into portrait device coordinates (+X right, +Y up)
        let devDir = devToARWorld.inverse.act(targetDir)
        let dx = devDir.x
        let dy = -devDir.y // SwiftUI screen Y increases downward
        if abs(dx) < 1e-4 && abs(dy) < 1e-4 { return (false, 0) }
        return (true, atan2(dy, dx))
    }

    private func cameraForwardVector(from transform: simd_float4x4) -> simd_float3 {
        return simd_normalize(simd_float3(
            -transform.columns.2.x,
            -transform.columns.2.y,
            -transform.columns.2.z
        ))
    }

    private func nearestUncapturedTarget(to forward: simd_float3, withinDegrees maxAngle: Float) -> (index: Int, angleDegrees: Float)? {
        var bestIndex: Int?
        var bestAngle: Float = maxAngle

        for (idx, target) in targets.enumerated() where !target.isCaptured {
            let dotVal = max(-1.0, min(1.0, simd_dot(forward, target.direction)))
            let angleDeg = acos(dotVal) * 180.0 / .pi
            if angleDeg < bestAngle {
                bestAngle = angleDeg
                bestIndex = idx
            }
        }

        guard let index = bestIndex else { return nil }
        return (index, bestAngle)
    }

    private func describeTrackingState(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .normal:
            return "Tracking Good"
        case .notAvailable:
            return "Tracking Unavailable"
        case .limited(let reason):
            switch reason {
            case .initializing: return "Initializing..."
            case .excessiveMotion: return "Move Slower"
            case .insufficientFeatures: return "Low Visual Detail"
            case .relocalizing: return "Relocalizing..."
            @unknown default: return "Tracking Limited"
            }
        }
    }
}
