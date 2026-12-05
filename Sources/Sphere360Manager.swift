import Foundation
import ARKit
import AVFoundation
import CoreMedia
import CoreMotion
import SceneKit
import UIKit
import Combine
import simd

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
    @Published private(set) var isStitching: Bool = false
    @Published private(set) var stitchProgress: Float = 0.0
    @Published private(set) var stitchStatusMessage: String = ""
    @Published var stitchedImage: UIImage?
    @Published var isPresentingViewer: Bool = false
    @Published var errorMessage: String?

    @Published var autoCaptureEnabled: Bool = true
    @Published var vignetteStrength: Float = 0.16
    @Published var sharpenStrength: Float = 0.0
    @Published var stitchResolution: StitchResolution = .uhd4K
    @Published var gainCompensationEnabled: Bool = true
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

        var bestFormat: ARConfiguration.VideoFormat?
        var bestPixels: CGFloat = 0
        for f in ARWorldTrackingConfiguration.supportedVideoFormats where f.captureDevicePosition == .back {
            let px: CGFloat = f.imageResolution.width * f.imageResolution.height
            if px > bestPixels {
                bestPixels = px
                bestFormat = f
            }
        }
        if let bestFormat {
            config.videoFormat = bestFormat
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

        // Brief handoff delay so ARSession fully releases camera hardware before AVCaptureSession starts
        captureSessionQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            let stillUltraWide = DispatchQueue.main.sync { self.lensMode == .ultraWide05x }
            guard stillUltraWide else { return }

            if !self.isUltraWideSessionConfigured {
                self.configureUltraWideCaptureSessionOnQueue()
            }
            if !self.ultraWideCaptureSession.isRunning {
                self.ultraWideCaptureSession.startRunning()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.lockController.prepareDeviceForPanorama()
            }
        }
    }

    private func stopUltraWideSession(completion: (() -> Void)?) {
        motionManager.stopDeviceMotionUpdates()
        stateLock.lock()
        hasValidMotionAttitude = false
        pendingUltraWideManualCapture = false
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
        guard !isStitching, !isPresentingViewer else { return }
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
        let res = stitchResolution
        let gainComp = gainCompensationEnabled

        isStitching = true
        stitchProgress = 0.0
        stitchStatusMessage = "Preparing \(tilesSnapshot.count) tiles for \(res.label) stitch..."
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
                progressHandler: { progress, message in
                    DispatchQueue.main.async {
                        self.stitchProgress = progress
                        self.stitchStatusMessage = message
                    }
                }
            )

            DispatchQueue.main.async {
                self.isStitching = false
                switch result {
                case .success(let image):
                    self.stitchProgress = 1.0
                    self.stitchStatusMessage = "Stitch complete!"
                    self.stitchedImage = image
                    self.isPresentingViewer = true
                case .failure(let error):
                    self.errorMessage = "Stitching failed: \(error.localizedDescription)"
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

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.errorMessage = "ARSession error: \(error.localizedDescription)"
        }
    }

    // MARK: - 0.5x AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard lensMode == .ultraWide05x else { return }

        if lockController.isLocked {
            lockController.enforceLockIfDrifted()
        }

        stateLock.lock()
        let devToARWorld = latestDeviceOrientationARWorld
        let hasMotion = hasValidMotionAttitude
        let manualRequested = pendingUltraWideManualCapture
        if manualRequested {
            pendingUltraWideManualCapture = false
        }
        stateLock.unlock()

        guard hasMotion else { return }

        // Camera sensor space -> Device space is -90° around +Z (matches native iPhone back camera orientation)
        let qCamToDevice = simd_quatf(angle: -.pi / 2.0, axis: SIMD3<Float>(0, 0, 1))
        let qCamToARWorld = devToARWorld * qCamToDevice
        let cameraTransform = simd_float4x4(qCamToARWorld)
        let forward = cameraForwardVector(from: cameraTransform)

        let timestamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))

        if manualRequested {
            let matchingIndex = nearestUncapturedTarget(to: forward, withinDegrees: 24.0)?.index
            captureUltraWideSampleBuffer(sampleBuffer, cameraTransform: cameraTransform, targetIndex: matchingIndex)
            return
        }

        processAlignmentAndAutoCapture(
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
        let isSteady = angularVelocityDeg <= maxAngularVelocityDegPerSec

        if isWithinThreshold && isSteady && autoCaptureEnabled && !isStitching && !isPresentingViewer && !isCapturingFrame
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
            lockController.lockAllParametersSync()
        } else {
            lockController.enforceLockIfDrifted(force: true)
        }

        if pivotOrigin == nil {
            let t = frame.camera.transform.columns.3
            pivotOrigin = simd_float3(t.x, t.y, t.z)
        }

        guard let copiedTile = copyPixelBufferToTile(
            pixelBuffer: frame.capturedImage,
            transform: frame.camera.transform,
            intrinsics: frame.camera.intrinsics,
            targetIndex: targetIndex
        ) else {
            isCapturingFrame = false
            return
        }

        commitCapturedTile(copiedTile, targetIndex: targetIndex)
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
            lockController.lockAllParametersSync()
        } else {
            lockController.enforceLockIfDrifted(force: true)
        }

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
