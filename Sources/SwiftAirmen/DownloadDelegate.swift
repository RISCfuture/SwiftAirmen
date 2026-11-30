#if canImport(Darwin)
  import Foundation
  import Synchronization

  /// Drives one download task: streams the body to disk, reports bytes received
  /// to a `ProgressManager` at most once per `reportInterval` bytes, and moves
  /// the finished file to its destination once the response validates.
  final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {

    private let request: URLRequest
    private let destination: URL
    private let progress: ProgressManager?
    private let reportInterval: Int64
    private let state = Mutex(State())

    init(request: URLRequest, destination: URL, progress: ProgressManager?, reportInterval: Int) {
      self.request = request
      self.destination = destination
      self.progress = progress
      self.reportInterval = Int64(reportInterval)
    }

    /// Starts `task` and waits for it to finish.
    ///
    /// - Throws: The transport error, an ``Errors/networkError(request:response:)``
    ///   for a non-2xx response, or the error from moving the file into place.
    func run(_ task: URLSessionDownloadTask) async throws {
      try await withCheckedThrowingContinuation { continuation in
        state.withLock { $0.continuation = continuation }
        task.resume()
      }
    }

    func urlSession(
      _: URLSession,
      downloadTask _: URLSessionDownloadTask,
      didWriteData _: Int64,
      totalBytesWritten: Int64,
      totalBytesExpectedToWrite: Int64
    ) {
      let isDue = state.withLock { state in
        guard totalBytesWritten - state.reportedByteCount >= reportInterval else { return false }
        state.reportedByteCount = totalBytesWritten
        return true
      }
      if isDue { report(received: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }

    func urlSession(
      _: URLSession,
      downloadTask: URLSessionDownloadTask,
      didFinishDownloadingTo location: URL
    ) {
      report(
        received: downloadTask.countOfBytesReceived,
        expected: downloadTask.countOfBytesExpectedToReceive
      )
      let outcome = Result {
        try validate(downloadTask)
        try moveIntoPlace(location)
      }
      state.withLock { $0.outcome = outcome }
    }

    func urlSession(
      _: URLSession,
      task _: URLSessionTask,
      didCompleteWithError error: (any Error)?
    ) {
      let (continuation, outcome) = state.withLock { ($0.continuation.take(), $0.outcome) }
      continuation?.resume(with: error.map { .failure($0) } ?? outcome)
    }

    private func report(received: Int64, expected: Int64) {
      guard let progress else { return }
      if expected > 0 {
        progress.setTotalCount(Int(clamping: expected))
        progress.totalByteCount = UInt64(expected)
      }
      progress.setCompletedCount(Int(clamping: received))
      progress.completedByteCount = UInt64(clamping: received)
    }

    private func validate(_ task: URLSessionDownloadTask) throws {
      guard let response = task.response else {
        preconditionFailure("A finished download task always has a response.")
      }
      try Downloader.validate(response, for: request)
    }

    // The system deletes `location` when the delegate callback returns, so the
    // file has to be moved before then.
    private func moveIntoPlace(_ location: URL) throws {
      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: location, to: destination)
    }

    private struct State {
      var continuation: CheckedContinuation<Void, any Error>?
      // Fails closed if the task completes without delivering a file.
      var outcome: Result<Void, any Error> = .failure(URLError(.badServerResponse))
      var reportedByteCount: Int64 = 0
    }
  }
#endif
