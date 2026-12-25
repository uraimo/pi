// The window's page in WebKit: a `WKWebView` of one Pi, on the Pi's own data store (PiDataStore.swift), with the host
// bridge (HostBridge.swift), the Navigation API shim for macOS versions whose WebKit lacks it (NavigationShim.swift),
// the navigation delegate (PageNavigation.swift, which also hands downloads to Downloads.swift) and the page's dialogs
// (PageDialogs.swift). It asks the window's model whether a load of the main frame loses the Pi (`losesThePi`), and
// tells it (PageModel.swift) what WebKit says of the page: its navigations and their failures, each as the model takes
// it, followed for the page's life, not a run's (the page and its navigations outlive a run, and a run started again
// misses none), and the page's address as it changes (also within a document).

import Foundation
import WebKit

/// The window's page of one Pi in WebKit.
@MainActor
final class PageHost {
	let webView: WKWebView
	/// The Pi's own data store.
	let store: WKWebsiteDataStore
	let bridge: HostBridge
	private let navigation: PageNavigation
	let dialogs = PageDialogs()
	/// The model told what happens to the page, held strongly: it holds nothing of the host, and lives as long as the
	/// page.
	private var model: PageModel?
	/// Key-value observations on the web view (its address), invalidated as the host goes.
	private var observations: [NSKeyValueObservation] = []

	isolated deinit {
		for observation in observations { observation.invalidate() }
		webView.configuration.userContentController.removeScriptMessageHandler(
			forName: HostBridge.handler, contentWorld: .page)
	}

	/// The page of the Pi whose data store is `storeID`, a link to another site going to `open`, its downloads to
	/// `downloads`.
	init(storeID: UUID, downloads: Downloads?, open: @escaping @MainActor (URL) -> Void) {
		let configuration = WKWebViewConfiguration()
		store = WKWebsiteDataStore(forIdentifier: storeID)
		configuration.websiteDataStore = store
		bridge = HostBridge(configuration: configuration)
		NavigationShim.install(in: configuration.userContentController)
		navigation = PageNavigation(downloads: downloads, open: open)
		webView = WKWebView(frame: .zero, configuration: configuration)
		// No trackpad swipe through the history or pinch zoom: Back and Forward are the bar's and the History menu's.
		webView.allowsBackForwardNavigationGestures = false
		webView.allowsMagnification = false
		// In every configuration and both variants (`com.earendil.pi-roam.dev`, `com.earendil.pi-roam`); tying it to
		// the packaged app's build configuration is ERNDL-1087's.
		webView.isInspectable = true
		webView.navigationDelegate = navigation
		webView.uiDelegate = dialogs
		bridge.outbox.page = webView
	}

	/// Tells `model` what happens to the page from now on, for the page's life: its bridge's messages, its navigations
	/// and its address.
	func tell(_ model: PageModel) {
		self.model = model
		bridge.onMessage = { message in model.take(message) }
		navigation.losesThePi = { url in model.losesThePi(at: url) }
		navigation.onEvent = { [weak self] event in self?.navigated(event) }
		observations = [
			webView.observe(\.url) { [weak self] _, _ in
				MainActor.assumeIsolated { self?.model?.addressChanged() }
			}
		]
	}

	/// Tells the model a navigation event of the web view.
	private func navigated(_ event: PageNavigation.Event) {
		switch event {
		case .startedProvisionalNavigation:
			model?.navigationStarted()
		case .committed:
			// The document before is gone, with its dialogs.
			dialogs.cancelOpen()
			model?.committed()
		case .finished:
			model?.finished()
		case .failed(let failure):
			if case .processEnded = failure { dialogs.cancelOpen() }
			model?.failed(failure)
		}
	}

	/// Has the page's dialogs and its navigation delegate trust what `state` names, and nothing else.
	func trust(_ state: WindowState) {
		let trusted = state.trustedOrigin
		if dialogs.origin != trusted { dialogs.origin = trusted }
		navigation.allowed = state.navigations
	}
}

extension WKWebView: BridgeOutbox.Page {
	/// Runs the bridge's script (`HostBridge.script`) for `message`, in a document on `origin` only.
	///
	/// - Throws: The script failed: its document went away under it, its process ended, or the page broke what it
	///   uses.
	@MainActor
	func runScript(_ message: HostMessage, origin: Origin) async throws {
		_ = try await callAsyncJavaScript(
			HostBridge.script, arguments: ["origin": origin.serialized, "json": message.json], in: nil,
			contentWorld: .page)
	}
}

extension WKWebView: PageSignIn.Evaluator {
	/// Runs `script` in the page's main frame and world (`callAsyncJavaScript`).
	///
	/// - Throws: The script threw, or its document went away under it.
	@MainActor
	func evaluate(_ script: String, arguments: [String: Any]) async throws -> Any? {
		try await callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
	}
}
