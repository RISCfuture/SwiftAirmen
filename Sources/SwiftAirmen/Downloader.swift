public import Foundation
import ZIPFoundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Downloads the airmen certificate registry from the FAA in CSV format. See
/// https://www.faa.gov/licenses_certificates/airmen_certification/releasable_airmen_download/
/// for more information about the structure and contents of the file.
///
/// Use the ``download(progress:)`` method to download the airmen database. This
/// method uses Swift's async/await and returns a file URL pointing to the
/// extracted CSV files. To observe download progress, hand it a `Subprogress`
/// from your own `ProgressManager`.
///
/// The file downloaded by this class can be used by ``Parser`` to parse airmen
/// records. See <doc:GettingStarted> for an example.
///
/// New airmen database editions are released monthly, named with the format
/// `MMYYYY`.
public class Downloader {

  private static let dataURLTemplate = URL.Template(
    "https://registry.faa.gov/database/CS{month}{year}.zip"
  )!
  private static let calendar = Calendar(identifier: .gregorian)
  private static let progressReportInterval = 1 << 20

  // One session for the life of the process: with the libcurl that Ubuntu 26.04
  // ships, FoundationNetworking aborts when a session that has made a request is
  // deallocated, whether or not it was invalidated first.
  private static let sharedSession = URLSession(configuration: .ephemeral)

  private let date: Date
  let workingDirectory: URL
  let session: URLSession

  /**
   Creates a new instance that will download airmen data for a given date.

   - Parameter date: The effective date of the airmen database (default
   today). The month and year portion of this date are used to select the
   effective database edition.
   - Parameter workingDirectory: The directory the file will be downloaded and
   unzipped to. Defaults to a temporary directory.
   */
  public convenience init(
    date: Date? = nil,
    workingDirectory: URL? = nil
  ) throws {
    try self.init(date: date, workingDirectory: workingDirectory, session: Self.sharedSession)
  }

  init(date: Date?, workingDirectory: URL?, session: URLSession) throws {
    self.date = date ?? Date()
    self.session = session
    self.workingDirectory =
      try workingDirectory
      ?? FileManager.default.url(
        for: .itemReplacementDirectory,
        in: .userDomainMask,
        appropriateFor: FileManager.default.temporaryDirectory,
        create: true
      )
  }

  static func validate(_ response: URLResponse, for request: URLRequest) throws {
    guard let httpResponse = response as? HTTPURLResponse,
      httpResponse.statusCode / 100 == 2
    else {
      throw Errors.networkError(request: request, response: response)
    }
  }

  func dataURL() -> URL {
    let components = Self.calendar.dateComponents([.month, .year], from: date)
    guard let month = components.month,
      let year = components.year
    else {
      fatalError("Couldn’t get month/year from date \(date).")
    }

    return URL(
      template: Self.dataURLTemplate,
      variables: [
        .init("month"): .text(unsafe String(format: "%02d", month)),
        .init("year"): .text(unsafe String(format: "%04d", year))
      ]
    )!
  }

  func zipfileLocation() -> URL {
    workingDirectory.appending(component: zipfileName(), directoryHint: .notDirectory)
  }

  func folderLocation() -> URL {
    workingDirectory.appending(component: folderName(), directoryHint: .isDirectory)
  }

  private func zipfileName() -> String { dataURL().lastPathComponent }

  private func folderName() -> String { dataURL().deletingPathExtension().lastPathComponent }

  /**
   Downloads and unzips the airmen database to a directory. This directory can
   be used by ``Parser`` to return airmen records.

   - Parameter progress: Optional progress sink, reporting bytes received. Stays
   indeterminate until the server declares a content length.
   - Returns: The URL of the downloaded airmen database.
   */
  public func download(progress: consuming Subprogress? = nil) async throws -> URL {
    let zipfile = try await _download(progress: progress?.start(totalCount: nil))
    return try unzip(url: zipfile)
  }

  private func _download(progress: ProgressManager?) async throws -> URL {
    let request = URLRequest(url: dataURL())
    try await fetch(request, to: zipfileLocation(), progress: progress)
    progress?.finish()
    return zipfileLocation()
  }

  #if canImport(Darwin)
    private func fetch(
      _ request: URLRequest,
      to destination: URL,
      progress: ProgressManager?
    ) async throws {
      let task = session.downloadTask(with: request)
      let delegate = DownloadDelegate(
        request: request,
        destination: destination,
        progress: progress,
        reportInterval: Self.progressReportInterval
      )
      task.delegate = delegate
      try await withTaskCancellationHandler {
        try await delegate.run(task)
      } onCancel: {
        task.cancel()
      }
    }
  #else
    private func fetch(
      _ request: URLRequest,
      to destination: URL,
      progress: ProgressManager?
    ) async throws {
      let (data, response) = try await session.data(for: request)
      try Self.validate(response, for: request)
      // One indivisible unit: without a streaming API there is nothing to
      // report until the whole body has arrived.
      progress?.totalByteCount = UInt64(data.count)
      progress?.completedByteCount = UInt64(data.count)
      progress?.setTotalCount(1)
      progress?.setCompletedCount(1)
      try data.write(to: destination)
    }
  #endif

  func unzip(url: URL) throws -> URL {
    let destination = folderLocation()
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.unzipItem(at: url, to: destination)
    return destination
  }
}
