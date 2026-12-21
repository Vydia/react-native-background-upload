//  VydiaRNFileUploader.swift

import Foundation
import Photos
import React
import UIKit
import UniformTypeIdentifiers

private let errorDomain = "RNUploader"
private let rejectCode = "RN Uploader"

private extension NSLock {
  func sync<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}

// MARK: - Session manager

/// Owns the background `URLSession` and its delegate callbacks.
///
/// The session (and iOS' delivery of finished background tasks) must outlive React Native
/// bridge reloads, so it lives in a process-wide singleton instead of in the module instance.
/// The module attaches itself as `eventSink` while JS is observing.
final class UploadSessionManager: NSObject, URLSessionDataDelegate {
  static let shared = UploadSessionManager()

  static let backgroundSessionId = "ReactNativeBackgroundUpload"

  private let lock = NSLock()
  private var _session: URLSession?
  private var responsesData: [Int: Data] = [:]
  private var backgroundCompletionHandler: (() -> Void)?
  private var nextUploadId: UInt = 0

  /// Called with `(eventName, body)`; set by the module while JS is observing.
  var eventSink: ((String, [String: Any]) -> Void)? {
    get { lock.sync { _eventSink } }
    set { lock.sync { _eventSink = newValue } }
  }
  private var _eventSink: ((String, [String: Any]) -> Void)?

  var session: URLSession {
    lock.lock()
    defer { lock.unlock() }
    if let session = _session { return session }

    let configuration = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionId)
    // Enforce a timeout: otherwise we never get an error if the server times out.
    configuration.timeoutIntervalForResource = 10 * 60
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    _session = session
    return session
  }

  /// Returns the existing session without creating one.
  var existingSession: URLSession? { lock.sync { _session } }

  func makeUploadId() -> String {
    lock.sync {
      defer { nextUploadId += 1 }
      return String(nextUploadId)
    }
  }

  func setBackgroundCompletionHandler(_ handler: (() -> Void)?) {
    lock.sync { backgroundCompletionHandler = handler }
  }

  /// Calls (once) and clears the stored background completion handler, if any.
  func finishBackgroundEvents() {
    let handler: (() -> Void)? = lock.sync {
      defer { backgroundCompletionHandler = nil }
      return backgroundCompletionHandler
    }
    handler?()
  }

  private var hasBackgroundCompletionHandler: Bool {
    lock.sync { backgroundCompletionHandler != nil }
  }

  // MARK: URLSessionTaskDelegate

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let uploadId = task.taskDescription ?? ""
    var body: [String: Any] = ["id": uploadId]

    let response = task.response as? HTTPURLResponse
    if let response {
      body["responseCode"] = response.statusCode
    }

    var headers: [String: Any] = [:]
    for (key, value) in response?.allHeaderFields ?? [:] {
      if let key = key as? String {
        headers[key.lowercased()] = value
      }
    }
    body["responseHeaders"] = headers

    // Data collected earlier by `didReceive data`.
    if let data = lock.sync({ responsesData.removeValue(forKey: task.taskIdentifier) }) {
      body["responseBody"] = String(data: data, encoding: .utf8) ?? NSNull()
    } else {
      body["responseBody"] = NSNull()
    }

    MultipartBodyWriter.removeBodyFile(forUploadId: uploadId)

    if let error {
      body["error"] = error.localizedDescription
      let isCancelled = (error as NSError).code == NSURLErrorCancelled
      emit(isCancelled ? "RNFileUploader-cancelled" : "RNFileUploader-error", body)
    } else {
      emit("RNFileUploader-completed", body)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64,
    totalBytesExpectedToSend: Int64
  ) {
    // For an unknown size the system reports NSURLSessionTransferSizeUnknown (-1).
    var progress: Float = -1
    if totalBytesExpectedToSend > 0 {
      progress = 100.0 * Float(totalBytesSent) / Float(totalBytesExpectedToSend)
    }
    emit("RNFileUploader-progress", ["id": task.taskDescription ?? "", "progress": progress])
  }

  // MARK: URLSessionDataDelegate

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard !data.isEmpty else { return }
    // Hold returned data so it can be picked up by `didCompleteWithError` later.
    lock.sync { responsesData[dataTask.taskIdentifier, default: Data()].append(data) }
  }

  // MARK: URLSessionDelegate

  // Lets the app *technically* wake up, run some code and sleep again. We call the
  // completion handler after a short delay (less than 5 seconds) if nobody did before.
  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    guard hasBackgroundCompletionHandler else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      self?.finishBackgroundEvents()
    }
  }

  // MARK: Events

  /// Emits an event after a short delay, to give JS listeners time to be set up.
  private func emit(_ name: String, _ body: [String: Any]) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.eventSink?(name, body)
    }
  }
}

// MARK: - Multipart body

/// Writes multipart/form-data bodies to disk. Background sessions can only upload from files,
/// and streaming to disk avoids loading big videos into memory.
enum MultipartBodyWriter {
  private static var directory: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("RNBackgroundUpload", isDirectory: true)
  }

  static func bodyFileURL(forUploadId uploadId: String) -> URL {
    let safeId = uploadId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
    return directory.appendingPathComponent("\(safeId).multipart")
  }

  static func removeBodyFile(forUploadId uploadId: String) {
    guard !uploadId.isEmpty else { return }
    try? FileManager.default.removeItem(at: bodyFileURL(forUploadId: uploadId))
  }

  static func write(
    boundary: String,
    fileURL: URL?,
    parameters: [String: String],
    fieldName: String?,
    to destination: URL
  ) throws {
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? fileManager.removeItem(at: destination)
    guard fileManager.createFile(atPath: destination.path, contents: nil) else {
      throw NSError(domain: errorDomain, code: 6, userInfo: [NSLocalizedDescriptionKey: "Could not create multipart body file."])
    }

    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }

    func write(_ string: String) throws {
      try output.write(contentsOf: Data(string.utf8))
    }

    for (key, value) in parameters {
      try write("--\(boundary)\r\n")
      try write("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n")
      try write("\(value)\r\n")
    }

    if let fileURL {
      let filename = fileURL.lastPathComponent
      try write("--\(boundary)\r\n")
      try write("Content-Disposition: form-data; name=\"\(fieldName ?? "file")\"; filename=\"\(filename)\"\r\n")
      try write("Content-Type: \(VydiaRNFileUploader.mimeType(forFileName: filename))\r\n\r\n")

      let input = try FileHandle(forReadingFrom: fileURL)
      defer { try? input.close() }
      while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        try output.write(contentsOf: chunk)
      }
      try write("\r\n")
    }

    try write("--\(boundary)--\r\n")
  }
}

// MARK: - React Native module

@objc(VydiaRNFileUploader)
final class VydiaRNFileUploader: RCTEventEmitter {
  private var isObserving = false

  /// Hands the system's background-session completion handler to the library.
  /// Call this from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
  @objc static func setBackgroundSessionCompletionHandler(_ handler: @escaping () -> Void) {
    UploadSessionManager.shared.setBackgroundCompletionHandler(handler)
  }

  override static func requiresMainQueueSetup() -> Bool { false }

  override func supportedEvents() -> [String]! {
    [
      "RNFileUploader-progress",
      "RNFileUploader-error",
      "RNFileUploader-cancelled",
      "RNFileUploader-completed",
      "RNFileUploader-bgExpired",
    ]
  }

  override func startObserving() {
    isObserving = true
    UploadSessionManager.shared.eventSink = { [weak self] name, body in
      guard let self, self.isObserving, self.bridge != nil else { return }
      self.sendEvent(withName: name, body: body)
    }
    // JS is ready to receive events: (re)create the background session so iOS
    // delivers tasks that completed while the app was not running.
    _ = UploadSessionManager.shared.session
  }

  override func stopObserving() {
    isObserving = false
    UploadSessionManager.shared.eventSink = nil
  }

  // MARK: File info

  /// Gets file info for a path such as `file:///var/mobile/.../tmp/trim.MOV`.
  /// Resolves e.g. `{mimeType: "video/quicktime", size: 2569900, exists: true, name: "trim.MOV", extension: "MOV"}`.
  @objc(getFileInfo:resolve:reject:)
  func getFileInfo(_ path: String, resolve: RCTPromiseResolveBlock, reject: RCTPromiseRejectBlock) {
    let fileURL = URL(string: path)
    let filePath = fileURL?.path ?? path
    let name = fileURL?.lastPathComponent ?? (path as NSString).lastPathComponent
    let exists = FileManager.default.fileExists(atPath: filePath)

    var params: [String: Any] = [
      "name": name,
      "extension": (name as NSString).pathExtension,
      "exists": exists,
    ]
    if exists {
      params["mimeType"] = Self.mimeType(forFileName: name)
      if let size = (try? FileManager.default.attributesOfItem(atPath: filePath))?[.size] as? NSNumber {
        params["size"] = size
      }
    }
    resolve(params)
  }

  static func mimeType(forFileName fileName: String) -> String {
    let ext = (fileName as NSString).pathExtension
    return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
  }

  // MARK: Upload

  /// Copies a PHAsset into a temp file so it can be uploaded (asset library URLs can't be uploaded directly).
  private func copyAssetToFile(_ assetUrl: String, completion: @escaping (Result<String, Error>) -> Void) {
    guard
      let url = URL(string: assetUrl),
      let asset = PHAsset.fetchAssets(withALAssetURLs: [url], options: nil).lastObject,
      let resource = PHAssetResource.assetResources(for: asset).first
    else {
      completion(.failure(NSError(
        domain: errorDomain,
        code: 5,
        userInfo: [NSLocalizedDescriptionKey: "Asset could not be fetched.  Are you missing permissions?"]
      )))
      return
    }

    let destination = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = true

    PHAssetResourceManager.default().writeData(for: resource, toFile: destination, options: options) { error in
      if let error {
        completion(.failure(error))
      } else {
        completion(.success(destination.absoluteString))
      }
    }
  }

  /// Starts a file upload. Resolves with the string ID of the upload.
  ///
  /// Options: `url`, `path`, `method` (default POST), `type` (`raw` | `multipart`), `field`,
  /// `customUploadId`, `headers`, `parameters` (multipart only).
  @objc(startUpload:resolve:reject:)
  func startUpload(_ options: NSDictionary, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    let manager = UploadSessionManager.shared
    let path = options["path"] as? String ?? ""
    let uploadId = (options["customUploadId"] as? String) ?? manager.makeUploadId()

    guard let urlString = options["url"] as? String, let requestUrl = URL(string: urlString) else {
      reject(rejectCode, "Request URL cannot be nil", nil)
      return
    }

    var request = URLRequest(url: requestUrl)
    request.httpMethod = options["method"] as? String ?? "POST"

    if let headers = options["headers"] as? [String: Any] {
      for (key, value) in headers {
        if let string = value as? String {
          request.setValue(string, forHTTPHeaderField: key)
        } else if let number = value as? NSNumber {
          request.setValue(number.stringValue, forHTTPHeaderField: key)
        }
      }
    }

    let isMultipart = (options["type"] as? String ?? "raw") == "multipart"
    let parameters = options["parameters"] as? [String: String] ?? [:]
    if !isMultipart, !parameters.isEmpty {
      reject(rejectCode, "Parameters supported only in multipart type", nil)
      return
    }
    let fieldName = options["field"] as? String

    let enqueue = { (fileURI: String) in
      do {
        let task: URLSessionUploadTask
        if isMultipart {
          let boundary = UUID().uuidString
          request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

          let bodyFile = MultipartBodyWriter.bodyFileURL(forUploadId: uploadId)
          try MultipartBodyWriter.write(
            boundary: boundary,
            fileURL: fileURI.isEmpty ? nil : URL(string: fileURI),
            parameters: parameters,
            fieldName: fieldName,
            to: bodyFile
          )
          task = manager.session.uploadTask(with: request, fromFile: bodyFile)
        } else {
          guard let fileURL = URL(string: fileURI) else {
            reject(rejectCode, "Invalid file path", nil)
            return
          }
          task = manager.session.uploadTask(with: request, fromFile: fileURL)
        }

        task.taskDescription = uploadId
        task.resume()
        resolve(uploadId)
      } catch {
        MultipartBodyWriter.removeBodyFile(forUploadId: uploadId)
        reject(rejectCode, error.localizedDescription, error)
      }
    }

    if path.hasPrefix("assets-library") {
      copyAssetToFile(path) { result in
        switch result {
        case .success(let tempFileUrl):
          enqueue(tempFileUrl)
        case .failure:
          reject(rejectCode, "Asset could not be copied to temp file.", nil)
        }
      }
    } else {
      enqueue(path)
    }
  }

  /// Cancels an upload by ID. Fires the "cancelled" event once the task is cancelled.
  @objc(cancelUpload:resolve:reject:)
  func cancelUpload(_ uploadId: String, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    UploadSessionManager.shared.existingSession?.getTasksWithCompletionHandler { _, uploadTasks, _ in
      uploadTasks.filter { $0.taskDescription == uploadId }.forEach { $0.cancel() }
    }
    resolve(true)
  }

  // MARK: Upload status

  private static func status(of task: URLSessionTask) -> [String: Any]? {
    let state: String
    switch task.state {
    case .running: state = "running"
    case .suspended: state = "pending"
    case .canceling: state = "cancelling"
    default: return nil // completed: no longer active
    }
    let total = task.countOfBytesExpectedToSend
    let sent = task.countOfBytesSent
    return [
      "id": task.taskDescription ?? "",
      "progress": total > 0 ? 100.0 * Double(sent) / Double(total) : 0,
      "state": state,
      "bytesSent": Double(sent),
      "totalBytes": Double(max(total, 0)),
    ]
  }

  private func activeStatuses(_ completion: @escaping ([[String: Any]]) -> Void) {
    UploadSessionManager.shared.session.getTasksWithCompletionHandler { _, uploadTasks, _ in
      completion(uploadTasks.compactMap { Self.status(of: $0) })
    }
  }

  /// Resolves the status of an active upload (`{id, progress, state, bytesSent, totalBytes}`), or `null`.
  @objc(getUploadById:resolve:reject:)
  func getUploadById(_ uploadId: String, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    activeStatuses { statuses in
      resolve(statuses.first { $0["id"] as? String == uploadId } ?? NSNull())
    }
  }

  /// Resolves the statuses of all active uploads.
  @objc(getUploadsList:reject:)
  func getUploadsList(_ resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    activeStatuses { resolve($0) }
  }

  // MARK: Background time

  /// Resolves with the remaining allowed background time, in seconds.
  @objc(getRemainingBgTime:reject:)
  func getRemainingBgTime(_ resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async {
      resolve(UIApplication.shared.backgroundTimeRemaining)
    }
  }

  /// Lets the OS suspend the app; call after enqueuing all requests.
  @objc(canSuspendIfBackground)
  func canSuspendIfBackground() {
    // Run with a delay to give JS some time.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
      UploadSessionManager.shared.finishBackgroundEvents()
    }
  }

  /// Requests background task time from the OS. Resolves with the task id.
  @objc(beginBackgroundTask:reject:)
  func beginBackgroundTask(_ resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    DispatchQueue.main.async { [weak self] in
      var taskId = UIBackgroundTaskIdentifier.invalid
      taskId = UIApplication.shared.beginBackgroundTask {
        // Always send the expiry event (even for an invalid id), without the usual delay.
        if let self, self.isObserving, self.bridge != nil {
          self.sendEvent(withName: "RNFileUploader-bgExpired", body: ["id": taskId.rawValue])
        }
        guard taskId != .invalid else { return }
        // Give JS a moment to finish: we have about 3-4 seconds.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
          UIApplication.shared.endBackgroundTask(taskId)
        }
      }
      resolve(taskId.rawValue)
    }
  }

  @objc(endBackgroundTask:resolve:reject:)
  func endBackgroundTask(_ taskId: Double, resolve: @escaping RCTPromiseResolveBlock, reject: @escaping RCTPromiseRejectBlock) {
    let identifier = UIBackgroundTaskIdentifier(rawValue: Int(taskId))
    DispatchQueue.main.async {
      if identifier != .invalid {
        UIApplication.shared.endBackgroundTask(identifier)
      }
      resolve(true)
    }
  }
}
