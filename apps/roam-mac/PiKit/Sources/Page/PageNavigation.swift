// Where the page may go, as the window's state allows it (`WindowState.navigations`): while the window opens the
// sign-in, only the load of `/_pi-roam/signed-in`; while it connects, checks or redeems, nothing; once signed in, the
// Pi's own pages but `/_pi-roam/signed-in` (Back from the root would land on a document that never says `ready`). A
// link to another site a person follows opens in the person's browser, as a browser would open it in another tab. A
// page's script that goes to another site opens nothing (as the Windows app, which opens outside only what a person
// started): WebKit tells a link followed apart, not a script's click on one. Frames inside the page are the page's
// business (its own content security policy decides), never a reason to open the browser. A load of the main frame that
// the window's model takes as its Pi lost (`losesThePi`: a Radius Pi's origin sending the page to the gateway's
// `/pi/forward`) is cancelled, in any state: the window signs in again instead.
//
// A download is a browser's, once signed in: a link with `download` clicked in a frame on the Pi's origin (the page
// itself, also a link it made and never put in its document, to a `blob:` or `data:` address too), and a navigation to
// an address of the Pi that answers a file to save (`Content-Disposition: attachment`) or one WebKit cannot show. Each
// becomes WebKit's download, which the app takes and saves into the Downloads folder (Downloads.swift); one the app
// cannot take (its web view in no window, or no downloads list) is cancelled, as is a download any other frame or state
// asks for. A file another site answers is left to WebKit, as before.

import Foundation
import WebKit

@MainActor
final class PageNavigation: NSObject, WKNavigationDelegate {
	/// A navigation lifecycle event of the web view, forwarded to the host (PageHost.swift).
	enum Event {
		case startedProvisionalNavigation
		case committed
		case finished
		case failed(PageFailure)
	}

	/// The navigations the window's state allows; none before the window model sets it.
	var allowed = WindowState.Navigations.none
	/// The app's downloads, which the page's go to; none: the page downloads nothing.
	private let downloads: Downloads?
	/// Opens a link to another site: in the person's browser (the window model's default).
	private let open: @MainActor (URL) -> Void
	/// Whether a load of the main frame to a URL lost the Pi, which the window's model then takes
	/// (`PageModel.losesThePi`); none before the host tells it the model.
	var losesThePi: @MainActor (URL) -> Bool = { _ in false }
	/// Navigation events of the web view, told to the host for the page's life.
	var onEvent: ((Event) -> Void)?

	/// Keeps the window where its state allows, giving links to other sites to `open` and downloads to `downloads`.
	init(downloads: Downloads?, open: @escaping @MainActor (URL) -> Void) {
		self.downloads = downloads
		self.open = open
		super.init()
	}

	func webView(
		_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences
	) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
		guard let url = navigationAction.request.url else { return (.cancel, preferences) }
		if navigationAction.shouldPerformDownload {
			return (download(from: navigationAction.sourceFrame, in: webView), preferences)
		}
		// A frame inside the page: the page's own business.
		if let target = navigationAction.targetFrame, !target.isMainFrame { return (.allow, preferences) }
		if navigationAction.targetFrame != nil, losesThePi(url) { return (.cancel, preferences) }
		switch allowed {
		case .none:
			return (.cancel, preferences)
		case .signInDocument(let origin):
			let policy: WKNavigationActionPolicy =
				navigationAction.targetFrame != nil && PageRoute.isSignInDocument(url, of: origin) ? .allow : .cancel
			return (policy, preferences)
		case .pi(let origin):
			// A link for a new window (`target="_blank"`) has no target frame: one a person follows opens in the
			// browser, also one to the Pi's own pages, until the app opens those in a window of its own (ERNDL-1207;
			// Opus, review round 24).
			if navigationAction.targetFrame != nil {
				if PageRoute.sameOrigin(url, origin) {
					return (PageRoute.isSignInDocument(url, of: origin) ? .cancel : .allow, preferences)
				}
				if url.scheme == "about" { return (.allow, preferences) }
			}
			if navigationAction.navigationType == .linkActivated,
				["http", "https", "mailto"].contains(url.scheme ?? "")
			{
				open(url)
			}
			return (.cancel, preferences)
		}
	}

	func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async
		-> WKNavigationResponsePolicy
	{
		// A file another site answers, or the Pi before the sign-in, stays WebKit's.
		guard Self.isFile(navigationResponse), let url = navigationResponse.response.url,
			PageRoute.sameOrigin(url, piOrigin)
		else {
			return .allow
		}
		return takesDownloads(in: webView) ? .download : .cancel
	}

	func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
		onEvent?(.startedProvisionalNavigation)
	}

	func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
		onEvent?(.committed)
	}

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		onEvent?(.finished)
	}

	func webView(
		_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
	) {
		onEvent?(.failed(.beforeCommit(error)))
	}

	func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
		onEvent?(.failed(.afterCommit(error)))
	}

	func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
		onEvent?(.failed(.processEnded))
	}

	func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
		downloads?.take(download)
	}

	func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
		downloads?.take(download)
	}

	/// Whether the app takes downloads from `webView`: the app has a downloads list and the web view is in a window.
	private func takesDownloads(in webView: WKWebView) -> Bool {
		downloads != nil && webView.window != nil
	}

	/// A download a link in `frame` asks for: WebKit's, once signed in, from a frame on the Pi's origin, while the app
	/// takes it; else none.
	private func download(from frame: WKFrameInfo, in webView: WKWebView) -> WKNavigationActionPolicy {
		guard let piOrigin, Origin(frame.securityOrigin) == Origin(piOrigin), takesDownloads(in: webView) else {
			return .cancel
		}
		return .download
	}

	/// The Pi's origin while signed in.
	private var piOrigin: URL? {
		if case .pi(let origin) = allowed { origin } else { nil }
	}

	/// Whether `response` is a file to save: one its server says so of (`Content-Disposition: attachment`), or one
	/// WebKit cannot show.
	private static func isFile(_ response: WKNavigationResponse) -> Bool {
		guard response.canShowMIMEType else { return true }
		let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
		return disposition?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
			== "attachment"
	}
}
