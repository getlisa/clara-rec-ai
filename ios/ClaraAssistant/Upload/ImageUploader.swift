import Observation
import UIKit

/// Drives image uploads to S3 and exposes just enough state for the live view to report on them.
@MainActor
@Observable
final class ImageUploader {
    enum Status: Equatable {
        case idle
        /// No bucket/credentials configured — uploading is simply off.
        case notConfigured
        case uploading
        case uploaded(uri: String)
        case failed(message: String)
    }

    private(set) var status: Status = .idle
    private(set) var authorPrefix = ""
    /// Shown briefly in the live view so the user sees what was actually captured.
    private(set) var lastCapture: UIImage?

    var isUploading: Bool { status == .uploading }
    var canRetry: Bool { if case .failed = status { return true }; return false }

    private let uploader = S3ImageUploader()
    /// In-flight uploads by content hash. Each capture uploads on its own: a second capture must
    /// never cancel the first, or a quick double press on the glasses loses a photo.
    private var tasks: [String: Task<Void, Never>] = [:]
    /// Captures already uploaded or in flight, so a repeat delivery from the SDK doesn't send the
    /// same photo twice. Removed again on failure, so a retry can go through.
    private var handled: Set<String> = []
    /// The newest capture. Only it drives `status`; an older one finishing late must not
    /// overwrite the banner for the photo just taken.
    private var latestDigest: String?
    private var lastJPEG: Data?

    func reset() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        handled = []
        latestDigest = nil
        lastJPEG = nil
        lastCapture = nil
        status = .idle
    }

    /// Uploads `jpeg` unless that exact capture is already uploaded or in flight.
    func uploadIfNeeded(jpeg: Data) {
        let digest = AwsV4Signer.sha256Hex(jpeg)
        guard !handled.contains(digest) else { return }
        start(jpeg: jpeg, digest: digest)
    }

    /// Re-sends the last capture — used by the retry action.
    func retry() {
        guard let jpeg = lastJPEG else { return }
        uploadIfNeeded(jpeg: jpeg)
    }

    private func start(jpeg: Data, digest: String) {
        let config = S3Config.fromBundle()
        let author = AuthorIdentity.current

        lastJPEG = jpeg
        lastCapture = UIImage(data: jpeg)
        authorPrefix = author.storagePrefix
        latestDigest = digest

        guard config.isConfigured else {
            Diag.log("upload", "S3 skipped: no bucket configured (ios/ClaraAssistant/Secrets.plist is missing)")
            status = .notConfigured
            return
        }

        handled.insert(digest)
        status = .uploading
        Diag.log("upload", "S3 upload started: \(jpeg.count / 1024) KB to bucket \(config.bucket)")
        let uploader = self.uploader
        tasks[digest] = Task { [weak self] in
            let result: Status
            do {
                let upload = try await uploader.upload(
                    config: config,
                    author: author,
                    jpeg: jpeg,
                    capturedAt: Date()
                )
                result = .uploaded(uri: upload.uri)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                result = .failed(message: message)
            }
            guard !Task.isCancelled else { return }
            self?.finish(digest, with: result)
        }
    }

    private func finish(_ digest: String, with result: Status) {
        tasks[digest] = nil
        switch result {
        case .failed(let message):
            handled.remove(digest)
            Diag.log("upload", "S3 upload failed: \(message)")
        case .uploaded(let uri):
            Diag.log("upload", "S3 upload done: \(uri)")
        default:
            break
        }
        guard digest == latestDigest else { return }
        status = result
    }
}
