import SwiftUI
import SceneKit
import Photos
import ImageIO
import UniformTypeIdentifiers
import CoreMotion
import simd

/// Interactive 360° spherical panorama viewer with flat equirectangular inspection mode
/// and GPano XMP-tagged JPEG export to the iOS Photos library.
struct SphereViewerView: View {
    let image: UIImage
    let onDismiss: () -> Void

    @State private var showFlatEquirect: Bool = false
    @State private var useGyroscope: Bool = false
    @State private var isSaving: Bool = false
    @State private var saveBannerText: String?
    @State private var saveSucceeded: Bool = false
    @State private var shareFileURL: URL?
    @State private var isPreparingShare: Bool = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if showFlatEquirect {
                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .ignoresSafeArea()
            } else {
                SceneKitSphereView(image: image, useGyroscope: useGyroscope)
                    .ignoresSafeArea()
            }

            // Top readability scrim so status bar & controls stay crisp over bright walls/sky
            VStack {
                LinearGradient(
                    colors: [Color.black.opacity(0.55), Color.black.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 120)
                .ignoresSafeArea(edges: .top)
                Spacer()
            }
            .allowsHitTesting(false)

            // Top & bottom controls overlay
            VStack {
                HStack(spacing: 12) {
                    Button(action: onDismiss) {
                        Label("Back", systemImage: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .foregroundColor(.white)

                    Spacer()

                    if !showFlatEquirect {
                        Button {
                            useGyroscope.toggle()
                        } label: {
                            Label("Gyro", systemImage: "gyroscope")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(
                                    useGyroscope ? AnyShapeStyle(CU.Palette.sphere.opacity(0.85)) : AnyShapeStyle(.ultraThinMaterial),
                                    in: Capsule()
                                )
                        }
                        .foregroundColor(useGyroscope ? .black : .white)
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showFlatEquirect.toggle()
                        }
                    } label: {
                        Label(showFlatEquirect ? "Sphere" : "Flat", systemImage: showFlatEquirect ? "globe" : "rectangle.split.2x1")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .foregroundColor(.white)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                if let banner = saveBannerText {
                    HStack(spacing: 8) {
                        Image(systemName: saveSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(saveSucceeded ? CU.Palette.success : CU.Palette.warning)
                        Text(banner)
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(showFlatEquirect ? "Equirectangular 2:1" : (useGyroscope ? "Move your iPhone to look around. Pinch to zoom." : "Drag to look around. Pinch to zoom."))
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.85))
                        Text("\(Int(image.size.width)) × \(Int(image.size.height))")
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.65))
                    }

                    Spacer()

                    HStack(spacing: 10) {
                        Button(action: sharePanorama) {
                            Group {
                                if isPreparingShare {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Image(systemName: "square.and.arrow.up")
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .frame(width: 42, height: 42)
                            .background(Color.white.opacity(0.18), in: Circle())
                        }
                        .disabled(isPreparingShare)

                        Button(action: saveToPhotos) {
                            HStack(spacing: 8) {
                                if isSaving {
                                    ProgressView()
                                        .tint(.black)
                                } else {
                                    Image(systemName: "square.and.arrow.down")
                                }
                                Text(isSaving ? "Saving" : "Save")
                                    .fontWeight(.semibold)
                            }
                            .font(.subheadline)
                            .foregroundColor(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color.white, in: Capsule())
                        }
                        .disabled(isSaving)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { cleanupShareFile() } }
        )) {
            if let url = shareFileURL {
                ActivityShareSheet(items: [url])
            }
        }
    }

    private func showTransientBanner(_ text: String, success: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            saveSucceeded = success
            saveBannerText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if self.saveBannerText == text {
                withAnimation(.easeInOut(duration: 0.25)) {
                    self.saveBannerText = nil
                }
            }
        }
    }

    private func sharePanorama() {
        guard !isPreparingShare else { return }
        isPreparingShare = true
        DispatchQueue.global(qos: .userInitiated).async {
            let url = Self.writeGPanoJPEG(image: image)
            DispatchQueue.main.async {
                self.isPreparingShare = false
                if let url {
                    self.shareFileURL = url
                } else {
                    self.showTransientBanner("Failed to prepare 360° JPEG.", success: false)
                }
            }
        }
    }

    private func cleanupShareFile() {
        if let url = shareFileURL {
            try? FileManager.default.removeItem(at: url)
            shareFileURL = nil
        }
    }

    private func saveToPhotos() {
        guard !isSaving else { return }
        isSaving = true
        saveBannerText = nil

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.isSaving = false
                    self.showTransientBanner("Photos permission denied. Enable in Settings.", success: false)
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                guard let tempURL = Self.writeGPanoJPEG(image: image) else {
                    DispatchQueue.main.async {
                        self.isSaving = false
                        self.showTransientBanner("Failed to encode GPano 360° JPEG.", success: false)
                    }
                    return
                }

                PHPhotoLibrary.shared().performChanges({
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, fileURL: tempURL, options: nil)
                }) { success, error in
                    try? FileManager.default.removeItem(at: tempURL)
                    DispatchQueue.main.async {
                        self.isSaving = false
                        if success {
                            self.showTransientBanner("Saved 360° panorama to Photos!", success: true)
                        } else {
                            self.showTransientBanner(error?.localizedDescription ?? "Save failed.", success: false)
                        }
                    }
                }
            }
        }
    }

    /// Encodes a high-quality JPEG with standard Google GPano XMP metadata so Photos
    /// and 360° viewers automatically recognize it as a full spherical panorama.
    private static func writeGPanoJPEG(image: UIImage) -> URL? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Sphere360_\(UUID().uuidString).jpg")

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let metadata = CGImageMetadataCreateMutable()
        let gpanoURI = "http://ns.google.com/photos/1.0/panorama/" as CFString
        let gpanoPrefix = "GPano" as CFString
        CGImageMetadataRegisterNamespaceForPrefix(metadata, gpanoURI, gpanoPrefix, nil)

        let tags: [(String, Any)] = [
            ("GPano:UsePanoramaViewer", "True"),
            ("GPano:ProjectionType", "equirectangular"),
            ("GPano:FullPanoWidthPixels", "\(width)"),
            ("GPano:FullPanoHeightPixels", "\(height)"),
            ("GPano:CroppedAreaImageWidthPixels", "\(width)"),
            ("GPano:CroppedAreaImageHeightPixels", "\(height)"),
            ("GPano:CroppedAreaLeftPixels", "0"),
            ("GPano:CroppedAreaTopPixels", "0"),
            ("GPano:InitialViewHeadingDegrees", "0"),
            ("GPano:InitialViewPitchDegrees", "0"),
            ("GPano:InitialViewHorizontalFOVDegrees", "90"),
            ("GPano:StitchingSoftware", "Orbit")
        ]

        for (path, value) in tags {
            CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFTypeRef)
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95
        ]
        CGImageDestinationAddImageAndMetadata(destination, cgImage, metadata, options as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return tempURL
    }
}

/// UIViewRepresentable wrapping an SCNView with an inside-out textured sphere,
/// pan/pinch controls, and optional CoreMotion gyroscope look-around.
private struct SceneKitSphereView: UIViewRepresentable {
    let image: UIImage
    let useGyroscope: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SCNView {
        let scnView = SCNView(frame: .zero)
        scnView.backgroundColor = .black
        scnView.antialiasingMode = .multisampling4X
        scnView.allowsCameraControl = false

        let scene = SCNScene()
        scnView.scene = scene

        // Inside-out sphere with horizontally mirrored U so interior view is un-mirrored
        let sphere = SCNSphere(radius: 10.0)
        sphere.segmentCount = 96

        let material = SCNMaterial()
        material.lightingModel = .constant
        material.cullMode = .front
        material.diffuse.contents = image
        material.diffuse.wrapS = .repeat
        material.diffuse.wrapT = .clamp
        material.diffuse.contentsTransform = SCNMatrix4Translate(SCNMatrix4MakeScale(-1, 1, 1), 1, 0, 0)
        sphere.materials = [material]

        let sphereNode = SCNNode(geometry: sphere)
        scene.rootNode.addChildNode(sphereNode)

        // Camera rig: yaw node -> pitch node -> camera
        let yawNode = SCNNode()
        let pitchNode = SCNNode()
        let camera = SCNCamera()
        camera.fieldOfView = 72.0
        camera.zNear = 0.1
        camera.zFar = 50.0
        pitchNode.camera = camera

        yawNode.addChildNode(pitchNode)
        scene.rootNode.addChildNode(yawNode)
        scnView.pointOfView = pitchNode

        context.coordinator.lastImage = image
        context.coordinator.yawNode = yawNode
        context.coordinator.pitchNode = pitchNode
        context.coordinator.camera = camera
        context.coordinator.setGyroscopeEnabled(useGyroscope)

        let panGesture = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        let pinchGesture = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        let doubleTapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTapGesture.numberOfTapsRequired = 2
        scnView.addGestureRecognizer(panGesture)
        scnView.addGestureRecognizer(pinchGesture)
        scnView.addGestureRecognizer(doubleTapGesture)

        return scnView
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        // Only touch the texture when the image really changed; re-assigning it on every SwiftUI
        // update (gyro toggle, save banner, ...) re-uploads a multi-megapixel texture and stutters.
        if context.coordinator.lastImage !== image,
           let sphereNode = uiView.scene?.rootNode.childNodes.first(where: { $0.geometry is SCNSphere }),
           let material = sphereNode.geometry?.firstMaterial {
            material.diffuse.contents = image
            context.coordinator.lastImage = image
        }
        context.coordinator.setGyroscopeEnabled(useGyroscope)
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        coordinator.setGyroscopeEnabled(false)
    }

    final class Coordinator: NSObject {
        weak var yawNode: SCNNode?
        weak var pitchNode: SCNNode?
        weak var camera: SCNCamera?
        var lastImage: UIImage?

        private let motionManager = CMMotionManager()
        private var gyroEnabled: Bool = false
        private var yaw: Float = 0.0
        private var pitch: Float = 0.0
        private var baseFOV: CGFloat = 72.0

        func setGyroscopeEnabled(_ enabled: Bool) {
            guard enabled != gyroEnabled else { return }
            gyroEnabled = enabled

            if enabled {
                guard motionManager.isDeviceMotionAvailable else { return }
                motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
                yawNode?.eulerAngles = SCNVector3Zero
                motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
                    guard let self, self.gyroEnabled, let q = motion?.attitude.quaternion else { return }
                    let qWorld = simd_quatf(angle: -.pi / 2.0, axis: SIMD3<Float>(1, 0, 0))
                    let qDevice = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
                    self.pitchNode?.simdOrientation = qWorld * qDevice
                }
            } else {
                motionManager.stopDeviceMotionUpdates()
                pitchNode?.simdOrientation = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
                yawNode?.eulerAngles.y = yaw
            }
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard !gyroEnabled, let view = gesture.view else { return }
            let translation = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)

            let sensitivity: Float = 0.0045
            yaw += Float(translation.x) * sensitivity
            pitch += Float(translation.y) * sensitivity
            let maxPitch: Float = 85.0 * .pi / 180.0
            pitch = max(-maxPitch, min(maxPitch, pitch))

            yawNode?.eulerAngles.y = yaw
            pitchNode?.eulerAngles.x = pitch
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let camera = camera else { return }
            if gesture.state == .began {
                baseFOV = camera.fieldOfView
            } else if gesture.state == .changed {
                let newFOV = baseFOV / gesture.scale
                camera.fieldOfView = max(35.0, min(105.0, newFOV))
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard !gyroEnabled else { return }
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.25
            pitch = 0.0
            pitchNode?.eulerAngles.x = 0.0
            camera?.fieldOfView = 72.0
            SCNTransaction.commit()
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
