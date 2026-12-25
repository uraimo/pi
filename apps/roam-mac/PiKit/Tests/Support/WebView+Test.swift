// Helpers for tests that drive a `WKWebView` directly (`HostBridgeTests`, `PageDialogsTests`, `PageSignInTests`,
// `NavigationShimTests`, `PiWindowModelTests`).

import Foundation
import WebKit

extension WKWebView {
	/// Runs `script` as the body of an async function in the page's main frame and content world.
	@MainActor
	@discardableResult
	func callJavaScript(_ script: String, arguments: [String: Any] = [:]) async throws -> Any? {
		try await callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
	}

	/// Loads `request` in a standalone test web view (one with no navigation delegate of its own) and waits until it
	/// finishes or fails.
	@MainActor
	func loadAndWait(_ request: URLRequest) async throws {
		try await awaitLoad { _ = self.load(request) }
	}

	/// Loads `url` in a standalone test web view and waits until it finishes or fails.
	@MainActor
	func loadAndWait(_ url: URL) async throws {
		try await loadAndWait(URLRequest(url: url))
	}

	/// Loads `html` in a standalone test web view and waits until it finishes or fails.
	@MainActor
	func loadHTMLAndWait(_ html: String, baseURL: URL? = nil) async throws {
		try await awaitLoad { _ = self.loadHTMLString(html, baseURL: baseURL) }
	}

	/// Loads a simulated response for `request` in a standalone test web view and waits until it finishes or fails.
	@MainActor
	func loadSimulatedAndWait(_ request: URLRequest, responseHTML: String) async throws {
		try await awaitLoad { _ = self.loadSimulatedRequest(request, responseHTML: responseHTML) }
	}

	/// Runs `start` while a temporary navigation delegate awaits `didFinish` or `didFail*`.
	@MainActor
	private func awaitLoad(_ start: () -> Void) async throws {
		let waiter = LoadWaiter()
		let previous = navigationDelegate
		navigationDelegate = waiter
		defer { navigationDelegate = previous }
		try await withCheckedThrowingContinuation { continuation in
			waiter.continuation = continuation
			start()
		}
	}
}

/// Waits for a single navigation of a standalone test web view to finish or fail.
@MainActor
private final class LoadWaiter: NSObject, WKNavigationDelegate {
	var continuation: CheckedContinuation<Void, any Error>?

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		continuation?.resume()
		continuation = nil
	}

	func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
		continuation?.resume(throwing: error)
		continuation = nil
	}

	func webView(
		_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
	) {
		continuation?.resume(throwing: error)
		continuation = nil
	}
}
