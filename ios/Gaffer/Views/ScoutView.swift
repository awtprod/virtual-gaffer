import AVFoundation
import GafferKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ScoutView: View {
    @Environment(ShootModel.self) private var shoot
    @State private var picks: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var loadError: String?
    @State private var loading = 0

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 8)]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if shoot.scout.isEmpty {
                        Text("Shoot the location from where the camera will be, then the walls and windows around it. Two to six photos, or a 10-second video, is plenty.")
                            .font(.body)
                            .foregroundStyle(Theme.dimChalk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(shoot.scout) { item in
                            ScoutTile(item: item,
                                      retry: { shoot.retryUpload(item.id) },
                                      remove: { shoot.removeScout(item.id) })
                        }
                        if loading > 0 {
                            RoundedRectangle(cornerRadius: 8).fill(Theme.plot)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(ProgressView().tint(Theme.spike))
                        }
                    }
                    if let loadError { NoticeView(kind: .failure, text: loadError) }
                    if let failed = shoot.scout.first(where: { if case .failed = $0.upload { return true } else { return false } }),
                       case let .failed(why) = failed.upload {
                        NoticeView(kind: .failure, text: "\(why) Tap a red tile to retry.")
                    }
                    HStack(spacing: 10) {
                        Button {
                            showCamera = true
                        } label: {
                            Label("Camera", systemImage: "camera")
                        }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))

                        PhotosPicker(selection: $picks, maxSelectionCount: 10, matching: .any(of: [.images, .videos])) {
                            Label("Library", systemImage: "photo.on.rectangle")
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                    if !UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Text("No camera here (Simulator). Use Library.")
                            .font(.footnote)
                            .foregroundStyle(Theme.dimChalk)
                    }
                }
                .padding(16)
            }
            ActionBar {
                Button {
                    shoot.step = .look
                } label: {
                    Text(shoot.scout.isEmpty ? "Add photos to continue" : "Next: describe the look")
                }
                .buttonStyle(SpikeButtonStyle())
                .disabled(shoot.scout.isEmpty)
            }
        }
        .onChange(of: picks) { _, items in
            guard !items.isEmpty else { return }
            picks = []
            Task { await load(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { result in
                showCamera = false
                Task { await handleCamera(result) }
            }
            .ignoresSafeArea()
        }
    }

    private func load(_ items: [PhotosPickerItem]) async {
        loadError = nil
        for item in items {
            loading += 1
            defer { loading -= 1 }
            do {
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                        throw ScoutError.unreadable
                    }
                    shoot.addScout(try await ScoutMedia.video(at: movie.url, source: nil))
                } else {
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw ScoutError.unreadable }
                    shoot.addScout(try ScoutMedia.photo(data: data, source: nil))
                }
            } catch {
                loadError = "Couldn't read one item: \(error.localizedDescription) Try picking it again."
            }
        }
    }

    private func handleCamera(_ result: CameraPicker.Result) async {
        do {
            switch result {
            case .cancelled: return
            case let .photo(image):
                guard let data = image.jpegData(compressionQuality: 0.85) else { throw ScoutError.unreadable }
                shoot.addScout(try ScoutMedia.photo(data: data, source: .phone))
            case let .video(url):
                shoot.addScout(try await ScoutMedia.video(at: url, source: .phone))
            case let .failed(why):
                loadError = why
            }
        } catch {
            loadError = "Couldn't use that capture: \(error.localizedDescription)"
        }
    }
}

enum ScoutError: Error, LocalizedError {
    case unreadable
    var errorDescription: String? { "The file couldn't be read." }
}

enum ScoutMedia {
    /// Re-encodes any image (HEIC, PNG…) as JPEG, max 2400 px on the long edge.
    /// `source`: `.phone` for an in-app capture, nil for a library pick (which camera took it is not known).
    static func photo(data: Data, source: MediaSource?) throws -> ScoutItem {
        guard let image = UIImage(data: data) else { throw ScoutError.unreadable }
        let scaled = image.scaledToFit(maxEdge: 2400)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else { throw ScoutError.unreadable }
        return ScoutItem(thumbnail: scaled.scaledToFit(maxEdge: 300), kind: .photo, contentType: .jpeg, body: .data(jpeg), source: source)
    }

    static func video(at url: URL, source: MediaSource?) async throws -> ScoutItem {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 300, height: 300)
        let thumb = try await gen.image(at: .zero).image
        let type: UploadContentType = url.pathExtension.lowercased() == "mp4" ? .mp4 : .quickTime
        return ScoutItem(thumbnail: UIImage(cgImage: thumb), kind: .video, contentType: type, body: .file(url), source: source)
    }
}

extension UIImage {
    func scaledToFit(maxEdge: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxEdge else { return self }
        let s = maxEdge / longest
        let target = CGSize(width: (size.width * s).rounded(), height: (size.height * s).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in draw(in: CGRect(origin: .zero, size: target)) }
    }
}

/// A picked video, copied out of the Photos sandbox to a temp file we own.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("scout-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

struct ScoutTile: View {
    var item: ScoutItem
    var retry: () -> Void
    var remove: () -> Void

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay(
                Image(uiImage: item.thumbnail)
                    .resizable()
                    .scaledToFill()
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottomLeading) { badge.padding(6) }
            .overlay(alignment: .topTrailing) {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Theme.chalk)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(.black.opacity(0.65)))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Remove")
            }
            .overlay {
                if case .failed = item.upload {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.fail, lineWidth: 3)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if case .failed = item.upload { retry() } }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(item.kind == .video ? "Video" : "Photo"), \(stateText)")
    }

    private var stateText: String {
        switch item.upload {
        case .waiting: return "waiting to upload"
        case let .uploading(p): return "uploading \(Int(p * 100)) percent"
        case .uploaded: return "uploaded"
        case .failed: return "upload failed, tap to retry"
        }
    }

    @ViewBuilder private var badge: some View {
        HStack(spacing: 4) {
            if item.kind == .video { Image(systemName: "video.fill") }
            switch item.upload {
            case .waiting:
                Image(systemName: "clock")
            case let .uploading(p):
                ProgressView(value: p).progressViewStyle(.circular).tint(Theme.spike).scaleEffect(0.7)
                Text("\(Int(p * 100))%").monospacedDigit()
            case .uploaded:
                Image(systemName: "checkmark").foregroundStyle(Theme.ok)
            case .failed:
                Image(systemName: "arrow.clockwise").foregroundStyle(Theme.fail)
                Text("Retry")
            }
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(Theme.chalk)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(.black.opacity(0.7)))
    }
}

/// UIImagePickerController for photo or short video capture.
struct CameraPicker: UIViewControllerRepresentable {
    enum Result {
        case photo(UIImage)
        case video(URL)
        case cancelled
        case failed(String)
    }

    var onDone: (Result) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        p.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        p.videoMaximumDuration = 15
        p.videoQuality = .typeHigh
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onDone: (Result) -> Void
        init(onDone: @escaping (Result) -> Void) { self.onDone = onDone }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL {
                // The picker deletes its temp file; keep our own copy.
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent("scout-\(UUID().uuidString).\(url.pathExtension)")
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    onDone(.video(dest))
                } catch {
                    onDone(.failed("Couldn't keep the video: \(error.localizedDescription)"))
                }
            } else if let image = info[.originalImage] as? UIImage {
                onDone(.photo(image))
            } else {
                onDone(.failed("The camera returned nothing usable. Try again."))
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onDone(.cancelled)
        }
    }
}
