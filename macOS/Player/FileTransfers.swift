import AppKit
import PlayerCore
import SwiftUI

/// Quitting and data removal must wait for cancelled file work, even after a new session
/// has taken over the Sharing page.
@MainActor
final class FileTasks {
  private var count = 0
  private var quitWait: CheckedContinuation<Void, Never>?
  var busy: Bool { count > 0 }

  func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    count += 1
    return Task {
      defer {
        count -= 1
        if !busy { quitWait.take()?.resume() }
      }
      await operation()
    }
  }

  /// One quit can be pending at a time. A stalled disk can cancel that quit,
  /// but the worker keeps its open file until it finishes recovery.
  func waitForQuit(within limit: Duration) async {
    guard busy, quitWait == nil else { return }
    let deadline = Task {
      do { try await Task.sleep(for: limit) } catch { return }
      if !Task.isCancelled { quitWait.take()?.resume() }
    }
    await withCheckedContinuation { quitWait = $0 }
    deadline.cancel()
  }
}

/// Moves only the files a person picks or drops. One transfer per session at a time.
@MainActor
final class FileTransfers: NSObject, ObservableObject, NSOpenSavePanelDelegate {
  @Published private(set) var busy = false
  @Published private(set) var status: String?

  private var task: Task<Void, Never>?
  private var panel: NSSavePanel?
  private var chosen: URL?
  private var sending = false
  /// Files are on their way. While a person is still choosing one, `busy` is true but not this.
  var copying: Bool { busy && (sending || chosen != nil) }
  private var disconnected = false

  func cancel() {
    task?.cancel()
    panel?.cancel(nil)
  }

  /// Call when the Android session ends. A running transfer keeps its final
  /// status, because a file may have reached the other side.
  func disconnect() {
    guard busy else {
      status = nil
      return
    }
    disconnected = true
    cancel()
  }

  func send(_ urls: [URL], model: LibraryModel) {
    guard !urls.isEmpty else { return }
    start(model) { record in await self.upload(urls, record: record, model: model) }
  }

  func choose(model: LibraryModel) {
    start(model) { record in
      let panel = NSOpenPanel()
      panel.title = "Send to Android"
      panel.prompt = "Send"
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = true
      self.status = "Choosing files…"
      guard await self.present(panel) else {
        self.status = nil
        return
      }
      await self.upload(panel.urls, record: record, model: model)
    }
  }

  func receive(model: LibraryModel) {
    start(model) { record in await self.download(record: record, model: model) }
  }

  private func start(
    _ model: LibraryModel, operation: @escaping @MainActor (SessionRecord) async -> Void
  ) {
    guard model.transfers === self else { return }
    guard !busy else {
      // Leave the running transfer's status in place.
      model.error = LibraryFailure(
        "A file transfer is already in progress", "Wait for it to finish, or cancel it.",
        recovery: .page(.sharing))
      model.bringForward?()
      return
    }
    guard let record = model.session.record, model.session.ready else {
      fail(
        "Couldn’t start the file transfer", "Start or resume Android before transferring files.",
        model: model, recovery: .page(.runtime))
      return
    }
    busy = true
    disconnected = false
    chosen = nil
    sending = false
    task = model.fileTasks.start { [self] in
      if Task.isCancelled {
        status = nil
      } else {
        await operation(record)
      }
      task = nil
      busy = false
      if model.transfers === self { model.session.pauseIfIdle() }
    }
  }

  private func upload(_ urls: [URL], record: SessionRecord, model: LibraryModel) async {
    for url in urls {
      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey])
      guard url.isFileURL, values?.isRegularFile == true, values?.isAliasFile != true else {
        fail(
          "Couldn’t send the files",
          "Nothing was sent. “\(url.lastPathComponent)” is not a readable, ordinary file. Folders, packages, links and aliases cannot be sent.",
          model: model)
        return
      }
    }
    sending = true
    let files = GuestFiles(route: record.guest.route)
    var saved: [String] = []
    for url in urls {
      let progress =
        urls.count > 1 ? " \(saved.count) of \(urls.count) files were confirmed saved." : ""
      guard !Task.isCancelled, isCurrent(record, model: model) else {
        let reason =
          disconnected
          ? "Android disconnected." : Task.isCancelled ? "Cancelled." : "Android stopped or paused."
        status = reason + progress
        return
      }
      let name = url.lastPathComponent
      status =
        urls.count == 1
        ? "Sending “\(name)”…" : "Sending “\(name)”, \(saved.count + 1) of \(urls.count)…"
      do {
        saved.append(try await files.send(url))
      } catch {
        // The reply can be lost, or cancelled, after Android has every byte.
        let check = "Check Android Downloads for “\(name)” before sending it again."
        if Task.isCancelled || error is CancellationError {
          let reason = disconnected ? "Android disconnected." : "Cancelled."
          status = "\(reason)\(progress) Android may have saved the current file. \(check)"
        } else {
          fail(
            "Couldn’t confirm the file transfer",
            "Could not confirm that “\(name)” was saved. \(model.session.connectionFailure(error))\(progress) \(check)",
            model: model, recovery: .system)
        }
        return
      }
    }
    status =
      saved.count == 1
      ? "Saved “\(saved[0])” to Android Downloads."
      : "Saved \(saved.count) files to Android Downloads."
  }

  private func download(record: SessionRecord, model: LibraryModel) async {
    guard !Task.isCancelled, isCurrent(record, model: model) else {
      status = nil
      return
    }
    do {
      try model.showSystem()
      status = "Choose a file in Android System…"
      let files = GuestFiles(route: record.guest.route)
      // Keep only the latest count. Chunks can arrive faster than the window redraws.
      let (counts, received) = AsyncStream.makeStream(
        of: Int64.self, bufferingPolicy: .bufferingNewest(1))
      var size: Int64?
      let progress = Task {
        for await count in counts {
          // Cancelling the copy doesn't cancel this reader until receive returns.
          guard !Task.isCancelled, task?.isCancelled == false, let chosen else { return }
          status = Self.saving(chosen, count, of: size)
        }
      }
      defer {
        received.finish()
        progress.cancel()
      }
      let saved = try await files.receive(progress: { received.yield($0) }) { offer in
        size = offer.size
        return await self.destination(offer, record: record, model: model)
      }
      progress.cancel()
      status = saved.map { "Saved “\($0.lastPathComponent)” on this Mac." } ?? "No file was saved."
    } catch let unfinished as GuestFiles.UnfinishedFile {
      let cancelled = Task.isCancelled || unfinished.cause is CancellationError
      let reason =
        cancelled
        ? (disconnected ? "Android disconnected." : "Cancelled.")
        : model.session.connectionFailure(unfinished.cause)
      let message = "\(reason) \(unfinished.advice)"
      status = message
      model.reportUnfinishedFile(message)
    } catch {
      if Task.isCancelled || error is CancellationError {
        let reason = disconnected ? "Android disconnected." : "Cancelled."
        // Cancellation can arrive just after the finished file was put in place.
        status =
          chosen.map { "\(reason) Check whether “\($0.lastPathComponent)” was saved on this Mac." }
          ?? "\(reason) Close the Android file picker if it is still open."
      } else {
        fail("Couldn’t save the file from Android", model.session.connectionFailure(error), model: model)
      }
    }
  }

  /// Android apps can leave out the size or get it wrong, so always show what has arrived.
  private static func saving(_ url: URL, _ count: Int64, of size: Int64?) -> String {
    let received = formatted(count)
    let progress = size.map { $0 >= count ? "\(received) of \(formatted($0))" : received }
    return "Saving “\(url.lastPathComponent)”, \(progress ?? received)…"
  }

  private static func formatted(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  private func destination(
    _ offer: GuestFiles.Offer, record: SessionRecord, model: LibraryModel
  ) async -> URL? {
    guard isCurrent(record, model: model) else { return nil }
    let name = offer.name
    let panel = NSSavePanel()
    panel.title = "Save from Android"
    panel.nameFieldStringValue = name
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    panel.showsTagField = false
    panel.delegate = self
    let size = offer.size.map(Self.formatted) ?? "size unknown"
    panel.message = "From Android, \(size)."
    status = "Choose where to save “\(name)” (\(size))…"
    guard await present(panel), isCurrent(record, model: model), let url = panel.url else {
      return nil
    }
    status = "Saving “\(url.lastPathComponent)”…"
    PlayerData.current.protect(url)
    chosen = url
    return url
  }

  /// The transfer never overwrites, so keep the save panel open on a used name.
  func panel(_ sender: Any, validate url: URL) throws {
    if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
      throw PlayerError(
        "Emulatte does not replace files. Choose a name that is not already used.")
    }
  }

  /// `cancel()` dismisses the panel, which also completes this wait.
  private func present(_ panel: NSSavePanel) async -> Bool {
    guard task?.isCancelled == false else { return false }
    self.panel = panel
    defer { self.panel = nil }
    let response = await withCheckedContinuation { continuation in
      panel.begin { continuation.resume(returning: $0) }
      NSApp.activate()
    }
    return response == .OK && task?.isCancelled == false
  }

  private func isCurrent(_ record: SessionRecord, model: LibraryModel) -> Bool {
    model.transfers === self && model.session.record?.id == record.id && model.session.ready
  }

  private func fail(
    _ title: String, _ message: String, model: LibraryModel, recovery: LibraryFailure.Recovery? = nil
  ) {
    status = message
    guard model.transfers === self else { return }
    model.error = LibraryFailure(title, message, recovery: recovery)
    model.bringForward?()
  }
}

struct FileTransferSection: View {
  @ObservedObject var transfers: FileTransfers
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager

  var body: some View {
    Section {
      LabeledContent("Mac to Android") {
        Button("Send Files…") { transfers.choose(model: model) }
          .disabled(!session.ready || transfers.busy)
      }
      LabeledContent("Android to Mac") {
        Button("Receive a File…") { transfers.receive(model: model) }
          .disabled(!session.ready || transfers.busy)
      }
      if transfers.busy {
        HStack {
          ProgressView().controlSize(.small)
          Text(transfers.status ?? "Transferring…").lineLimit(3)
          Spacer()
          Button("Cancel", action: transfers.cancel)
        }
      } else if let status = transfers.status {
        Text(status).foregroundStyle(.secondary).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
    } header: {
      Text("Files")
    } footer: {
      Text(
        session.ready
          ? "Sent files are saved in Android Downloads. To receive a file, choose it in Android, then choose where to save it on this Mac. Existing Mac files are not replaced."
          : "Start or resume Android to transfer files.")
    }
  }
}
