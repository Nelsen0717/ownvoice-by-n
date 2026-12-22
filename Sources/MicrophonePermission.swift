import Foundation

/// A system permission prompt can remain pending while the app is in the
/// background. Do not leave the recording UI waiting indefinitely, or start
/// recording after the user has already cancelled that attempt.
@MainActor
final class MicrophonePermissionRequest {
    private var continuation: CheckedContinuation<Bool, Error>?
    private var deadline: Task<Void, Never>?
    private var completed = false

    func wait(timeoutNanoseconds: UInt64 = 30_000_000_000,
              request: (@escaping @Sendable (Bool) -> Void) -> Void) async throws -> Bool {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                deadline = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                    self?.finish(.failure(VoiceError.message("麥克風尚未取得允許。請在 macOS 的原聲提示按「允許」，再重新開始；這次尚未錄音。")))
                }
                request { [weak self] allowed in
                    Task { @MainActor in self?.finish(.success(allowed)) }
                }
            }
        }, onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        })
    }

    private func finish(_ result: Result<Bool, Error>) {
        guard !completed else { return }
        completed = true
        deadline?.cancel(); deadline = nil
        continuation?.resume(with: result); continuation = nil
    }
}
