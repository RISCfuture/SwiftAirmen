import Foundation
import Synchronization
import Testing
import ZIPFoundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

@testable import SwiftAirmen

@Suite
struct `Downloader tests` {

  // Lives for the whole process, as FoundationNetworking aborts when a session
  // that has made a request is deallocated.
  private static let stubSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: configuration)
  }()

  let testResourcesURL = Bundle.module.resourceURL!
    .appendingPathComponent("TestResources")

  private func makeWorkingDirectory() throws -> URL {
    try FileManager.default.url(
      for: .itemReplacementDirectory,
      in: .userDomainMask,
      appropriateFor: FileManager.default.temporaryDirectory,
      create: true
    )
  }

  private func edition(year: Int) -> Date? {
    DateComponents(calendar: .init(identifier: .gregorian), year: year, month: 1).date
  }

  /// Creates a downloader whose requests are answered by `StubURLProtocol`
  /// with `statusCode` and `body`. Use a distinct `year` per test so the stubs
  /// don’t collide.
  private func makeStubbedDownloader(year: Int, statusCode: Int, body: Data) throws -> Downloader {
    let downloader = try Downloader(
      date: edition(year: year),
      workingDirectory: makeWorkingDirectory(),
      session: Self.stubSession
    )
    StubURLProtocol.stub(downloader.dataURL(), statusCode: statusCode, body: body)
    return downloader
  }

  private func zippedFixture() throws -> Data {
    let zipfile = try makeWorkingDirectory().appendingPathComponent("fixture.zip")
    try FileManager.default.zipItem(
      at: testResourcesURL.appendingPathComponent("PILOT_BASIC.csv"),
      to: zipfile,
      shouldKeepParent: false
    )
    return try Data(contentsOf: zipfile)
  }

  private func makeDownloaderWithZippedFixture() throws -> Downloader {
    let downloader = try Downloader(
      date: edition(year: 2024),
      workingDirectory: makeWorkingDirectory()
    )

    let fixture = testResourcesURL.appendingPathComponent("PILOT_BASIC.csv")
    try FileManager.default.zipItem(
      at: fixture,
      to: downloader.zipfileLocation(),
      shouldKeepParent: false
    )
    return downloader
  }

  @Test
  func `builds the archive URL with a zero-padded month and four-digit year`() throws {
    let downloader = try Downloader(
      date: DateComponents(calendar: .init(identifier: .gregorian), year: 2024, month: 1).date,
      workingDirectory: FileManager.default.temporaryDirectory
    )

    #expect(
      downloader.dataURL().absoluteString == "https://registry.faa.gov/database/CS012024.zip"
    )
  }

  @Test
  func `unzips a downloaded archive`() throws {
    let downloader = try makeDownloaderWithZippedFixture()

    let extractedFolder = try downloader.unzip(url: downloader.zipfileLocation())
    #expect(extractedFolder == downloader.folderLocation())

    let extractedFile = extractedFolder.appendingPathComponent("PILOT_BASIC.csv")
    let fixture = testResourcesURL.appendingPathComponent("PILOT_BASIC.csv")
    #expect(try Data(contentsOf: extractedFile) == Data(contentsOf: fixture))
  }

  @Test
  func `overwrites a previously-extracted folder when unzipping`() throws {
    let downloader = try makeDownloaderWithZippedFixture()

    _ = try downloader.unzip(url: downloader.zipfileLocation())
    _ = try downloader.unzip(url: downloader.zipfileLocation())
  }

  @Test
  func `downloads and unzips the archive, reporting bytes received`() async throws {
    let archive = try zippedFixture()
    let downloader = try makeStubbedDownloader(year: 2030, statusCode: 200, body: archive)
    let progress = ProgressManager(totalCount: 1)

    let folder = try await downloader.download(progress: progress.subprogress(assigningCount: 1))

    let extractedFile = folder.appendingPathComponent("PILOT_BASIC.csv")
    let fixture = testResourcesURL.appendingPathComponent("PILOT_BASIC.csv")
    #expect(try Data(contentsOf: extractedFile) == Data(contentsOf: fixture))
    #expect(progress.isFinished)
    #expect(progress.summary(of: \.totalByteCount) == UInt64(archive.count))
    #expect(progress.summary(of: \.completedByteCount) == UInt64(archive.count))
  }

  @Test
  func `throws a network error and keeps no archive for a non-2xx response`() async throws {
    let downloader = try makeStubbedDownloader(
      year: 2031,
      statusCode: 404,
      body: Data("Not Found".utf8)
    )

    let error = try await #require(throws: Errors.self) { try await downloader.download() }

    guard case .networkError(_, let response) = error else {
      Issue.record("Expected a network error, got \(error)")
      return
    }
    #expect((response as? HTTPURLResponse)?.statusCode == 404)
    #expect(!FileManager.default.fileExists(atPath: downloader.zipfileLocation().path))
  }
}

/// Answers each request from a canned status code and body registered for its
/// URL.
private final class StubURLProtocol: URLProtocol {
  private static let stubs = Mutex<[URL: Stub]>([:])

  static func stub(_ url: URL, statusCode: Int, body: Data) {
    stubs.withLock { $0[url] = Stub(statusCode: statusCode, body: body) }
  }

  override static func canInit(with _: URLRequest) -> Bool { true }

  override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let stub = Self.stubs.withLock({ $0[url] }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
      return
    }
    let response = HTTPURLResponse(
      url: url,
      statusCode: stub.statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Length": String(stub.body.count)]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: stub.body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private struct Stub {
    let statusCode: Int
    let body: Data
  }
}
