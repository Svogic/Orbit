import SwiftUI
import ARKit
import AVFoundation
import SceneKit

struct Sphere360ToolView: View {
    var onClose: (() -> Void)? = nil
    @StateObject private var manager = Sphere360Manager()
    @State private var showSettingsSheet: Bool = false
    @State private var flashOpacity: Double = 0.0
    @State private var pendingLens: LensMode?
    @State private var showGallery: Bool = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            // Live camera + 3D spherical target dots (1x ARKit or 0.5x Ultra-Wide + Gyro)
            if manager.lensMode == .wide1x {
                ARCameraContainerView(manager: manager)
                    .ignoresSafeArea()
            } else {
                UltraWideCameraContainerView(manager: manager)
                    .ignoresSafeArea()
            }

            // Shown while a camera is starting, so a slow lens switch never looks like a crash
            if manager.isCameraStarting {
                ZStack {
                    Color.black
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text("Starting camera")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Subtle top & bottom gradient scrims for clean legibility over bright scenes
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.50), Color.black.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 140)
                Spacer()
                LinearGradient(
                    colors: [Color.black.opacity(0.0), Color.black.opacity(0.62)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 210)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Center targeting reticle + orbiting directional guide arrow
            ReticleOverlayView(
                isAligned: manager.isAlignedWithTarget,
                progress: manager.alignmentProgress,
                showDirectionArrow: manager.showDirectionArrow,
                directionAngleRadians: manager.targetDirectionAngleRadians
            )
            .allowsHitTesting(false)

            // Crisp shutter flash feedback
            Color.white
                .opacity(flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // Main HUD overlay
            VStack(spacing: 12) {
                topStatusBar
                Spacer()
                bottomControlDeck
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 14)

            // Stitching progress modal
            if manager.isStitching {
                stitchingProgressOverlay
            }

            // Gallery lives on its own host view: SwiftUI only reliably supports one cover per view
            Color.clear
                .frame(width: 0, height: 0)
                .fullScreenCover(isPresented: $showGallery) {
                    GalleryView { showGallery = false }
                }
        }
        .onChange(of: showGallery) { _, shown in
            manager.captureSuspended = shown
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { manager.appDidEnterBackground() }
        }
        .animation(.easeOut(duration: 0.25), value: manager.isCameraStarting)
        .confirmationDialog(
            "Switch lens?",
            isPresented: Binding(get: { pendingLens != nil }, set: { if !$0 { pendingLens = nil } }),
            titleVisibility: .visible
        ) {
            Button("Switch and discard \(manager.capturedTiles.count) shots", role: .destructive) {
                if let mode = pendingLens { manager.switchLensMode(mode) }
                pendingLens = nil
            }
            Button("Keep capturing", role: .cancel) { pendingLens = nil }
        } message: {
            Text("Shots from the two lenses can't be combined.")
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            manager.startSession()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            manager.pauseSession()
        }
        .onChange(of: manager.captureFlashTrigger) { _, _ in
            flashOpacity = 0.30
            withAnimation(.easeOut(duration: 0.20)) {
                flashOpacity = 0.0
            }
        }
        .fullScreenCover(isPresented: $manager.isPresentingViewer) {
            if let stitched = manager.stitchedImage {
                SphereViewerView(image: stitched, galleryItem: manager.stitchedGalleryItem) {
                    manager.isPresentingViewer = false
                }
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            StitchSettingsSheet(manager: manager)
                .presentationDetents([.medium, .large])
        }
        .alert("Orbit", isPresented: Binding(
            get: { manager.errorMessage != nil },
            set: { if !$0 { manager.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                manager.errorMessage = nil
            }
        } message: {
            Text(manager.errorMessage ?? "")
        }
    }

    // MARK: - Top HUD

    private var topStatusBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                if let onClose {
                    HubButton(action: onClose)
                }

                // Automatic hardware exposure/WB/focus lock indicator
                if let snap = manager.lockController.snapshot, manager.lockController.isLocked {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.green)
                        Text("ISO \(Int(round(snap.iso)))  \(snap.shutterDisplayString)  \(Int(round(snap.colorTemperatureKelvin)))K")
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .cuGlass(Capsule())
                } else {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(CU.Palette.sphere)
                            .frame(width: 7, height: 7)
                        Text("Aim at a dot to begin")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .cuGlass(Capsule())
                }

                Spacer()

                // Tracking state indicator (compact pill only when AR tracking is limited)
                if manager.lensMode == .wide1x && manager.trackingStateText != "Tracking Good" {
                    Text(manager.trackingStateText)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(CU.Palette.warning)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .cuGlass(Capsule())
                }

                // Gallery: every stitched 360° is saved here automatically
                GalleryEntryButton { showGallery = true }

                // Settings button
                CUIconButton(systemName: "slider.horizontal.3", label: "Stitch settings") {
                    showSettingsSheet = true
                }
            }

            // Completion celebration pill
            if manager.isSphereComplete {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(CU.Palette.success)
                    Text("All shots captured. Tap Stitch.")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .cuGlass(Capsule())
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            } else if manager.isParallaxWarningActive {
                // Real-time nodal pivot parallax warning for indoor/close-range captures
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .foregroundColor(CU.Palette.warning)
                    Text("Rotate around the lens. \(manager.pivotDriftCentimeters) cm off centre")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(CU.Palette.warning)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.65), in: Capsule())
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: manager.isParallaxWarningActive)
        .animation(.easeInOut(duration: 0.2), value: manager.isSphereComplete)
        .animation(.easeInOut(duration: 0.2), value: manager.lockController.isLocked)
    }

    // MARK: - Capture hint

    private var captureHint: String? {
        if manager.isStitching || manager.isSphereComplete || manager.isCameraStarting { return nil }
        if manager.lensMode == .wide1x && manager.trackingStateText == "Move Slower" { return "Move slower" }
        if manager.lensMode == .wide1x && manager.trackingStateText == "Low Visual Detail" {
            return "Point at something with more detail"
        }
        if manager.isAlignedWithTarget { return "Hold steady" }
        if manager.capturedTiles.isEmpty { return "Tilt until the ring meets a dot" }
        return manager.showDirectionArrow ? "Follow the arrow to the next dot" : nil
    }

    // MARK: - Bottom Control Deck

    private var bottomControlDeck: some View {
        VStack(spacing: 12) {
            if let hint = captureHint {
                Text(hint)
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.8), radius: 3)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
                    .id(hint)
            }

            // Apple-Camera-style 0.5x / 1x lens switcher (when device has Ultra-Wide)
            if manager.isUltraWideAvailable {
                HStack(spacing: 6) {
                    ForEach([LensMode.ultraWide05x, LensMode.wide1x]) { mode in
                        let selected = manager.lensMode == mode
                        Button {
                            guard mode != manager.lensMode else { return }
                            if manager.capturedTiles.isEmpty {
                                manager.switchLensMode(mode)
                            } else {
                                pendingLens = mode
                            }
                        } label: {
                            Text(mode == .ultraWide05x ? "0.5×" : "1×")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(selected ? CU.Palette.sphere : .white.opacity(0.85))
                                .frame(width: 46, height: 38)
                                .background(
                                    selected ? Color.black.opacity(0.65) : Color.clear,
                                    in: Circle()
                                )
                        }
                        .disabled(manager.isStitching || manager.isCameraStarting)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .cuGlass(Capsule())
            }

            // Minimal progress pill
            HStack(spacing: 10) {
                Text("\(manager.capturedTargetCount) / \(manager.totalTargetCount)")
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundColor(.white)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.18))
                        Capsule()
                            .fill(manager.isSphereComplete ? CU.Palette.success : CU.Palette.sphere)
                            .frame(width: max(0, geo.size.width * manager.completionFraction))
                            .animation(.easeOut(duration: 0.25), value: manager.completionFraction)
                    }
                }
                .frame(height: 5)

                Text(manager.stitchResolution == .uhd6K ? "6K" : "4K")
                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                    .foregroundColor(.white.opacity(0.75))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .cuGlass(Capsule())

            // Clean Apple-Camera-style control row (no manual lock button — locks automatically on Shot #1)
            HStack(spacing: 0) {
                // Left pair: Reset + Undo
                HStack(spacing: 12) {
                    Button(action: manager.resetCapture) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(manager.capturedTiles.isEmpty ? .white.opacity(0.35) : .white)
                            .frame(width: 48, height: 48)
                            .cuGlass(Circle())
                    }
                    .disabled(manager.capturedTiles.isEmpty)
                    .accessibilityLabel("Reset capture")

                    Button(action: manager.undoLastCapture) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(manager.capturedTiles.isEmpty ? .white.opacity(0.35) : .white)
                            .frame(width: 48, height: 48)
                            .cuGlass(Circle())
                    }
                    .disabled(manager.capturedTiles.isEmpty)
                    .accessibilityLabel("Undo last shot")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Center: Manual shutter button
                Button(action: {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    manager.manualCapture()
                }) {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 3)
                            .frame(width: 74, height: 74)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 62, height: 62)
                    }
                }
                .accessibilityLabel("Capture tile")

                // Right: Stitch 360° action pill with progress ring
                HStack {
                    Button(action: manager.stitchPanorama) {
                        HStack(spacing: 6) {
                            Text("Stitch")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(manager.capturedTiles.isEmpty ? .white.opacity(0.38) : .black)
                        .padding(.horizontal, 18)
                        .frame(height: 48)
                        .background(
                            manager.capturedTiles.isEmpty
                                ? Color.white.opacity(0.14)
                                : (manager.isSphereComplete ? CU.Palette.success : CU.Palette.sphere),
                            in: Capsule()
                        )
                    }
                    .disabled(manager.capturedTiles.isEmpty || manager.isStitching)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    // MARK: - Stitching Overlay

    private var stitchingProgressOverlay: some View {
        ZStack {
            Color.black.opacity(0.78).ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView()
                    .scaleEffect(1.3)
                    .tint(CU.Palette.sphere)
                Text("Stitching")
                    .font(.headline)
                    .foregroundColor(.white)
                Text(manager.stitchStatusMessage)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                Text("Keep Orbit open until it finishes")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.55))
                ProgressView(value: Double(manager.stitchProgress))
                    .tint(CU.Palette.sphere)
                    .frame(width: 240)
                Text("\(Int(round(manager.stitchProgress * 100)))%")
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundColor(CU.Palette.sphere)
                Button("Cancel") { manager.cancelStitch() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.top, 2)
            }
            .padding(28)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.horizontal, 32)
        }
    }
}

// MARK: - Reticle & Directional Arrow Overlay

private struct ReticleOverlayView: View {
    let isAligned: Bool
    let progress: Float
    let showDirectionArrow: Bool
    let directionAngleRadians: Float

    var body: some View {
        ZStack {
            // Outer alignment ring
            Circle()
                .stroke(isAligned ? CU.Palette.warning.opacity(0.95) : Color.white.opacity(0.60), lineWidth: 2.2)
                .frame(width: 64, height: 64)

            // Hold-steady auto-capture progress arc
            if progress > 0 {
                Circle()
                    .trim(from: 0, to: CGFloat(progress))
                    .stroke(CU.Palette.success, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                    .frame(width: 64, height: 64)
                    .rotationEffect(.degrees(-90))
            }

            // Center dot
            Circle()
                .fill(isAligned ? CU.Palette.warning : Color.white.opacity(0.85))
                .frame(width: 6, height: 6)

            // Orbiting directional chevron pointing toward the nearest uncaptured dot
            if showDirectionArrow && !isAligned {
                let orbitRadius: CGFloat = 50
                let dx = cos(CGFloat(directionAngleRadians)) * orbitRadius
                let dy = sin(CGFloat(directionAngleRadians)) * orbitRadius

                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .heavy))
                    .foregroundColor(CU.Palette.sphere)
                    .shadow(color: .black.opacity(0.75), radius: 3)
                    .rotationEffect(.radians(Double(directionAngleRadians)))
                    .offset(x: dx, y: dy)
            }
        }
        .animation(.easeOut(duration: 0.1), value: isAligned)
        .animation(.easeOut(duration: 0.15), value: showDirectionArrow)
    }
}

// MARK: - Settings Sheet

private struct StitchSettingsSheet: View {
    @ObservedObject var manager: Sphere360Manager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section("Output") {
                    Picker("Resolution", selection: $manager.stitchResolution) {
                        ForEach(StitchResolution.allCases) { res in
                            Text(res.label).tag(res)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Reduce ghosting (moving people)", isOn: $manager.ghostReductionEnabled)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Sharpening")
                            Spacer()
                            Text(String(format: "%.0f%%", manager.sharpenStrength * 100))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $manager.sharpenStrength, in: 0.0...0.85, step: 0.05)
                    }
                }

                Section("While capturing") {
                    Toggle("Auto-capture when aligned", isOn: $manager.autoCaptureEnabled)
                    Toggle("Stitch when all shots are captured", isOn: $manager.autoStitchWhenComplete)
                    Toggle("Match exposure between shots", isOn: $manager.gainCompensationEnabled)
                    Toggle("Correct parallax (1x mode)", isOn: $manager.parallaxCompensationEnabled)
                    Toggle("12MP shots (1x mode)", isOn: $manager.highResShotsEnabled)
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Vignette correction")
                            Spacer()
                            Text(String(format: "%.2f", manager.vignetteStrength))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $manager.vignetteStrength, in: 0.0...0.35, step: 0.02)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Sky protection")
                            Spacer()
                            Text(String(format: "-%.1f EV", manager.skyProtectionStops))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $manager.skyProtectionStops, in: 0.0...1.5, step: 0.1)
                    }
                } header: {
                    Text("Lens")
                } footer: {
                    Text("Exposure, white balance and focus lock on the first shot. The defaults (0.16 vignette, no sharpening, -0.7 EV sky protection) suit most scenes. Sky protection applies when the first shot is taken.")
                }
            }
            .cuFormStyle()
            .navigationTitle("Stitch settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - ARSCNView & Ultra-Wide Camera Wrappers

private struct ARCameraContainerView: UIViewRepresentable {
    let manager: Sphere360Manager

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = manager.session
        view.automaticallyUpdatesLighting = false
        view.autoenablesDefaultLighting = false
        view.rendersCameraGrain = false
        view.rendersMotionBlur = false
        view.scene = SCNScene()
        manager.arSceneView = view
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        if manager.arSceneView !== uiView {
            manager.arSceneView = uiView
        }
    }
}

private final class UltraWidePreviewHostView: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()
    let scnView = SCNView(frame: .zero)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black

        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)

        scnView.backgroundColor = .clear
        scnView.isOpaque = false
        scnView.autoenablesDefaultLighting = false
        scnView.allowsCameraControl = false
        addSubview(scnView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
        scnView.frame = bounds
    }
}

private struct UltraWideCameraContainerView: UIViewRepresentable {
    let manager: Sphere360Manager

    func makeUIView(context: Context) -> UltraWidePreviewHostView {
        let host = UltraWidePreviewHostView(frame: .zero)
        host.previewLayer.session = manager.ultraWideCaptureSession
        manager.ultraWideSceneView = host.scnView
        return host
    }

    func updateUIView(_ uiView: UltraWidePreviewHostView, context: Context) {
        if uiView.previewLayer.session !== manager.ultraWideCaptureSession {
            uiView.previewLayer.session = manager.ultraWideCaptureSession
        }
        if manager.ultraWideSceneView !== uiView.scnView {
            manager.ultraWideSceneView = uiView.scnView
        }
    }
}
