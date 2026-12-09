import SwiftUI

/// In-app library of every 360° Orbit has stitched.
struct GalleryView: View {
    let onClose: () -> Void

    @ObservedObject private var store = GalleryStore.shared
    @State private var opening: GalleryItem?
    @State private var viewing: ViewingItem?
    @State private var pendingDelete: GalleryItem?
    @State private var toast: String?
    @State private var toastOK = true

    private struct ViewingItem: Identifiable {
        let item: GalleryItem
        let image: UIImage
        var id: String { item.id }
    }

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 10)]

    var body: some View {
        NavigationStack {
            ZStack {
                CU.Palette.background.ignoresSafeArea()

                if store.items.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(store.items) { item in
                                cell(for: item)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 8)

                        Text("\(store.items.count) 360° · \(ByteCountFormatter.string(fromByteCount: Int64(store.totalBytes), countStyle: .file))\nAlso in the Files app, under Orbit.")
                            .font(.caption2)
                            .multilineTextAlignment(.center)
                            .foregroundColor(CU.Palette.textTertiary)
                            .padding(.vertical, 20)
                    }
                }

                if let toast {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: toastOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(toastOK ? CU.Palette.success : CU.Palette.warning)
                            Text(toast)
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 8)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

                if opening != nil {
                    ProgressView()
                        .tint(.white)
                        .padding(24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .navigationTitle("Gallery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onClose)
                }
            }
            .toolbarBackground(CU.Palette.background, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .onAppear { store.reload() }
        .confirmationDialog(
            "Delete this 360°?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let item = pendingDelete { store.delete(item) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("This removes it from Orbit. Copies in Photos are not affected.")
        }
        .fullScreenCover(item: $viewing) { v in
            SphereViewerView(image: v.image, galleryItem: v.item) {
                viewing = nil
            }
        }
    }

    // MARK: Cells

    private func cell(for item: GalleryItem) -> some View {
        Button {
            open(item)
        } label: {
            GalleryThumbnail(item: item, inPhotos: store.isInPhotos(item))
        }
        .buttonStyle(.plain)
        .contextMenu {
            ShareLink(item: item.url) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            Button {
                store.saveToPhotos(item) { ok, message in showToast(message, ok: ok) }
            } label: {
                Label(store.isInPhotos(item) ? "Save to Photos again" : "Save to Photos",
                      systemImage: "square.and.arrow.down")
            }
            Button(role: .destructive) {
                pendingDelete = item
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 40, weight: .light))
                .foregroundColor(CU.Palette.sphere)
            Text("No 360° photos yet")
                .font(.headline)
                .foregroundColor(.white)
            Text("Every photo you stitch is saved here automatically.")
                .font(.footnote)
                .foregroundColor(CU.Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    private func open(_ item: GalleryItem) {
        guard opening == nil else { return }
        opening = item
        Task {
            let image = await store.loadFullImage(for: item)
            opening = nil
            if let image {
                viewing = ViewingItem(item: item, image: image)
            } else {
                showToast("Couldn't open this file.", ok: false)
            }
        }
    }

    private func showToast(_ text: String, ok: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toast = text
            toastOK = ok
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if toast == text {
                withAnimation(.easeInOut(duration: 0.25)) { toast = nil }
            }
        }
    }
}

// MARK: - Thumbnail

private struct GalleryThumbnail: View {
    let item: GalleryItem
    let inPhotos: Bool

    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(CU.Palette.surface)
                .aspectRatio(2, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ProgressView().tint(.white.opacity(0.5))
                    }
                }
                .clipped()

            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                .frame(height: 38)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)

            HStack(spacing: 4) {
                Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.white)
                Spacer(minLength: 0)
                if inPhotos {
                    Image(systemName: "checkmark.icloud")
                        .font(.caption2)
                        .foregroundColor(CU.Palette.success)
                        .accessibilityLabel("In Photos")
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(CU.Palette.hairline, lineWidth: 0.5))
        .task(id: item.id) {
            if let cached = GalleryStore.shared.cachedThumbnail(for: item) {
                image = cached
            } else {
                image = await GalleryStore.shared.thumbnail(for: item)
            }
        }
    }
}

// MARK: - Entry button for the capture HUD

/// Shows the newest 360° as a round thumbnail (or a generic icon when empty). Opens the gallery.
struct GalleryEntryButton: View {
    let action: () -> Void

    @ObservedObject private var store = GalleryStore.shared
    @State private var thumb: UIImage?

    var body: some View {
        Button {
            CUHaptics.tap()
            action()
        } label: {
            ZStack {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 36, height: 36)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(CU.Palette.sphere, lineWidth: 1.5))
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .cuGlass(Circle())
                }
            }
            .frame(width: CU.Metrics.minTap, height: CU.Metrics.minTap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Gallery")
        .task(id: store.items.first?.id) {
            if let first = store.items.first {
                if let cached = GalleryStore.shared.cachedThumbnail(for: first) {
                    thumb = cached
                } else {
                    thumb = await GalleryStore.shared.thumbnail(for: first)
                }
            } else {
                thumb = nil
            }
        }
    }
}
