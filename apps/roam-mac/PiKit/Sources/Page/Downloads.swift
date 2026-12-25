// The app's downloads: one list for every window, as Safari's, newest first (owner, 2026-12-16), saved into the
// person's Downloads folder without asking where (Safari's default).
//
// - Taking them: `PageNavigation` (the web view's `WKNavigationDelegate`) hands every `WKDownload` WebKit creates for
//   a `.download` policy decision to `Downloads.take(_:)`. WebKit then downloads as a browser does: the name the
//   server's `Content-Disposition`, the link's `download` attribute or the address gives (sanitized, "Unknown" for
//   none), the bytes of a `blob:` or `data:` link read by WebKit itself, the file quarantined as downloaded.
// - Saving them: each into the Downloads folder under that name, made unique as Finder names a second file (`a.txt`,
//   `a 2.txt`, before both parts of a compressed tar's extension), as WebKit writes only into a file that does not
//   exist yet. While one runs, its progress is published on its file for Finder (the bar on its icon); its end bounces
//   the Dock's Downloads stack; what a stopped or failed one wrote is removed.
// - The list (DownloadsList.swift): opened in one window at a time (`shownIn`); Clear takes the downloads that ended
//   out of it, never their files.

import Foundation
import OSLog
import Observation
import WebKit

/// The app's downloads, newest first, saved into the person's Downloads folder.
@MainActor
@Observable
public final class Downloads {
	/// The downloads, newest first.
	private(set) var items: [Download] = []
	/// The window whose list is open (its value's `window`), if any.
	var shownIn: UUID?
	/// The folder downloads go to; none: each fails.
	@ObservationIgnored private let folder: URL?
	/// Tells the system that the file at a URL finished downloading.
	@ObservationIgnored fileprivate let finished: @MainActor (URL) -> Void

	/// The downloads of the app: into the person's Downloads folder, each end bouncing the Dock's Downloads stack.
	public convenience init() {
		self.init(
			folder: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
			finished: { url in
				DistributedNotificationCenter.default().post(
					name: Notification.Name("com.apple.DownloadFileFinished"), object: url.path)
			})
	}

	/// Downloads into `folder` (none: each fails), telling `finished` each file that ended.
	init(folder: URL?, finished: @escaping @MainActor (URL) -> Void) {
		self.folder = folder
		self.finished = finished
	}

	/// Takes `download`, which WebKit started: it comes first in the list and goes to the Downloads folder.
	func take(_ download: WKDownload) {
		items.insert(Download(download, list: self), at: 0)
	}

	/// Whether Clear takes anything out: a download that ended.
	var canClear: Bool { items.contains { !$0.isRunning } }

	/// Takes the downloads that ended out of the list (never their files); the list closes once it is empty.
	func clear() {
		items.removeAll { !$0.isRunning }
		if items.isEmpty { shownIn = nil }
	}

	/// Opens the list in the window `window`, or closes it there; nothing while the list is empty.
	func toggle(in window: UUID) {
		guard !items.isEmpty else { return }
		shownIn = shownIn == window ? nil : window
	}

	/// Whether the list is open in the window `window`: set, it opens there (closing it in any other); cleared, it
	/// closes there.
	subscript(shownIn window: UUID) -> Bool {
		get { shownIn == window }
		set {
			if newValue {
				shownIn = window
			} else if shownIn == window {
				shownIn = nil
			}
		}
	}

	// MARK: - Where each goes

	/// Where a download WebKit suggests `suggested` for goes: a new file in the Downloads folder, none that exists or
	/// that another download running goes to; none without a Downloads folder.
	fileprivate func destination(for suggested: String) -> URL? {
		guard let folder else { return nil }
		do {
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		} catch {
			Logger.window.error("no Downloads folder: \(error, privacy: .public)")
			return nil
		}
		let running = Set(items.compactMap { $0.isRunning ? $0.file?.lastPathComponent : nil })
		return Self.destination(for: suggested, in: folder) { name in
			running.contains(name) || FileManager.default.fileExists(atPath: folder.appending(path: name).path)
		}
	}

	/// The file in `folder` for the name `suggested`: the first of its names (`a.txt`, `a 2.txt`, `a 3.txt`) that
	/// `taken` (a name in the folder) does not hold.
	nonisolated static func destination(for suggested: String, in folder: URL, taken: (String) -> Bool) -> URL {
		// The number goes before the extension, before both parts of a compressed tar's; after a hidden file's name.
		var (base, ext) = (suggested, "")
		if let dot = suggested.lastIndex(of: "."), dot != suggested.startIndex {
			(base, ext) = (String(suggested[..<dot]), String(suggested[dot...]))
			if base.lowercased().hasSuffix(".tar"), base.count > ".tar".count {
				(base, ext) = (String(base.dropLast(".tar".count)), String(base.suffix(".tar".count)) + ext)
			}
		}
		var name = suggested
		var number = 2
		while taken(name) {
			name = "\(base) \(number)\(ext)"
			number += 1
		}
		return folder.appending(path: name, directoryHint: .notDirectory)
	}

}

/// One download of the app's list: the delegate of WebKit's `WKDownload`.
@MainActor
@Observable
final class Download: NSObject, Identifiable, WKDownloadDelegate {
	/// Where a download is.
	enum State: Equatable {
		/// WebKit has not asked where it goes yet.
		case starting
		/// It runs: `received` bytes of `expected` (none while the server said no length).
		case running(received: Int64, expected: Int64?)
		/// It ended, `size` bytes in its file.
		case finished(size: Int64)
		/// It failed, or found no file to go to; nothing of it is left.
		case failed
		/// The person stopped it; nothing of it is left.
		case stopped
	}

	/// Its file in the Downloads folder, once WebKit asked where it goes.
	private(set) var file: URL?
	/// Its file's name, none before WebKit asked where it goes.
	var name: String { file?.lastPathComponent ?? "" }
	private(set) var state = State.starting
	@ObservationIgnored private var download: WKDownload?
	@ObservationIgnored private weak var list: Downloads?
	/// Its progress published on its file for Finder, while it runs.
	@ObservationIgnored private var published: Progress?
	@ObservationIgnored private var progress: NSKeyValueObservation?

	/// The download `download` WebKit started, in `list`.
	init(_ download: WKDownload, list: Downloads) {
		self.download = download
		self.list = list
		super.init()
		download.delegate = self
	}

	/// Whether it still runs (it may also still be waiting for a file).
	var isRunning: Bool {
		switch state {
		case .starting, .running: true
		case .finished, .failed, .stopped: false
		}
	}

	/// Stops it: what WebKit wrote of it is removed once WebKit stopped writing.
	func stop() {
		guard isRunning else { return }
		let active = download
		ended(.stopped)
		active?.cancel { [file] _ in
			if let file { try? FileManager.default.removeItem(at: file) }
		}
	}

	func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String)
		async -> URL?
	{
		guard isRunning, let destination = list?.destination(for: suggestedFilename) else {
			ended(.failed)
			return nil
		}
		file = destination
		state = .running(received: 0, expected: nil)
		follow(download.progress, at: destination)
		return destination
	}

	func downloadDidFinish(_ download: WKDownload) {
		guard isRunning else { return }
		ended(.finished(size: download.progress.completedUnitCount))
		if let file { list?.finished(file) }
	}

	func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
		guard isRunning else { return }
		Logger.window.error("a download failed: \(error, privacy: .public)")
		ended(.failed)
	}

	/// Publishes the progress of the download on `destination` for Finder, and follows it for the list.
	///
	/// WebKit's download reports its progress on the main thread; the list's update hops there all the same.
	private func follow(_ progress: Progress, at destination: URL) {
		let published = Progress(totalUnitCount: 1)
		published.kind = .file
		published.fileURL = destination
		published.fileOperationKind = .downloading
		published.addChild(progress, withPendingUnitCount: 1)
		published.publish()
		self.published = published
		self.progress = progress.observe(\.completedUnitCount, options: [.initial]) { [weak self] progress, _ in
			let received = progress.completedUnitCount
			let expected = progress.totalUnitCount > 0 ? progress.totalUnitCount : nil
			Task { @MainActor in
				guard let self, case .running = self.state else { return }
				self.state = .running(received: received, expected: expected)
			}
		}
	}

	/// It ended as `state`: its progress is no longer published, WebKit's download handle is released, and what a
	/// failed one wrote is removed.
	private func ended(_ state: State) {
		self.state = state
		download?.delegate = nil
		download = nil
		progress?.invalidate()
		progress = nil
		published?.unpublish()
		published = nil
		if state == .failed, let file { try? FileManager.default.removeItem(at: file) }
	}
}
