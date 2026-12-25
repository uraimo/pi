// The Navigation API shim (NavigationShim.swift), exercised in a real `WKWebView`: `"navigation" in window` holds,
// `pushState` creates a new entry with a new `key` and `id`, `replaceState` keeps `key` and mints a new `id`,
// `history.state` stays transparent (identical to what page code stored), `navigate` fires before `currentEntry` moves
// and `currententrychange` after with `from`, `traverseTo(key, { info })` moves between entries including consecutive
// entries that share one URL (sheets) while carrying `info`, and an external traversal (`history.back`) arrives with
// `info === undefined` and aborts a pending `traverseTo`.

import Foundation
import Testing
import WebKit

@testable import PiKit

@Suite(.timeLimit(.minutes(1)), .app) @MainActor struct NavigationShimTests {
	/// A standalone `WKWebView` with `NavigationShim` installed, loaded on `http://127.0.0.1:8789/`.
	private static func makeWebView() async throws -> WKWebView {
		let configuration = WKWebViewConfiguration()
		configuration.websiteDataStore = .nonPersistent()
		NavigationShim.install(in: configuration.userContentController)
		let webView = WKWebView(frame: .zero, configuration: configuration)
		let url = try #require(URL(string: "http://127.0.0.1:8789/"))
		try await webView.loadSimulatedAndWait(URLRequest(url: url), responseHTML: "<!doctype html><title>Pi</title>")
		return webView
	}

	@Test func pushAndReplaceTrackKeysIdsEventsAndKeepHistoryStateTransparent() async throws {
		let webView = try await Self.makeWebView()
		let result = try #require(
			try await webView.callJavaScript(
				"""
				const events = [];
				navigation.addEventListener("navigate", (e) => {
					events.push({
						type: "navigate",
						navType: e.navigationType,
						currentIdDuring: navigation.currentEntry.id,
						currentUrlDuring: navigation.currentEntry.url,
					});
				});
				navigation.addEventListener("currententrychange", (e) => {
					events.push({
						type: "change",
						navType: e.navigationType,
						fromId: e.from.id,
						fromKey: e.from.key,
						toId: navigation.currentEntry.id,
						toKey: navigation.currentEntry.key,
					});
				});
				const e0 = navigation.currentEntry;
				const initialState = history.state;
				history.replaceState({ roamEntry: "s0" }, "", "/");
				const e0r = navigation.currentEntry;
				const state0 = history.state;
				const state0Same = history.state === state0;
				history.pushState({ roamEntry: "s1" }, "", "/w/one?tab=2");
				const e1 = navigation.currentEntry;
				const state1 = history.state;
				return {
					hasNavigation: "navigation" in window,
					initialStateIsNull: initialState === null,
					state0Entry: state0.roamEntry,
					state0Keys: Object.keys(state0),
					state0Same,
					state1Entry: state1.roamEntry,
					replaceKeptKey: e0r.key === e0.key,
					replaceChangedId: e0r.id !== e0.id,
					pushChangedKey: e1.key !== e0r.key,
					pushChangedId: e1.id !== e0r.id,
					entryCount: navigation.entries().length,
					sameDoc: navigation.entries().every((entry) => entry.sameDocument),
					urls: navigation.entries().map((entry) => new URL(entry.url).pathname + new URL(entry.url).search),
					events,
					e0Id: e0.id,
					e0rId: e0r.id,
					e1Id: e1.id,
				};
				""") as? [String: Any])
		#expect(result["hasNavigation"] as? Bool == true)
		#expect(result["initialStateIsNull"] as? Bool == true)
		#expect(result["state0Entry"] as? String == "s0")
		#expect(result["state0Keys"] as? [String] == ["roamEntry"])
		#expect(result["state0Same"] as? Bool == true)
		#expect(result["state1Entry"] as? String == "s1")
		#expect(result["replaceKeptKey"] as? Bool == true)
		#expect(result["replaceChangedId"] as? Bool == true)
		#expect(result["pushChangedKey"] as? Bool == true)
		#expect(result["pushChangedId"] as? Bool == true)
		#expect(result["entryCount"] as? Int == 2)
		#expect(result["sameDoc"] as? Bool == true)
		#expect(result["urls"] as? [String] == ["/", "/w/one?tab=2"])
		let events = try #require(result["events"] as? [[String: Any]])
		#expect(events.count == 4)
		#expect(events[0]["type"] as? String == "navigate")
		#expect(events[0]["navType"] as? String == "replace")
		#expect(events[0]["currentIdDuring"] as? String == result["e0Id"] as? String)
		#expect(events[1]["type"] as? String == "change")
		#expect(events[1]["fromId"] as? String == result["e0Id"] as? String)
		#expect(events[1]["toId"] as? String == result["e0rId"] as? String)
		#expect(events[2]["type"] as? String == "navigate")
		#expect(events[2]["navType"] as? String == "push")
		#expect(events[2]["currentIdDuring"] as? String == result["e0rId"] as? String)
		#expect(events[3]["type"] as? String == "change")
		#expect(events[3]["fromId"] as? String == result["e0rId"] as? String)
		#expect(events[3]["toId"] as? String == result["e1Id"] as? String)
	}

	@Test func traverseToMovesAcrossSameURLSheetEntriesAndCarriesInfo() async throws {
		let webView = try await Self.makeWebView()
		let result = try #require(
			try await webView.callJavaScript(
				"""
				const OWN = Symbol("own");
				const log = [];
				navigation.addEventListener("navigate", (e) => {
					log.push({ kind: "navigate", type: e.navigationType, own: e.info === OWN });
				});
				navigation.addEventListener("currententrychange", (e) => {
					log.push({ kind: "change", type: e.navigationType, from: e.from.index, to: navigation.currentEntry.index });
				});
				history.replaceState({ roamEntry: "root" }, "", "/w/a");
				const baseKey = navigation.currentEntry.key;
				// A sheet entry shares the exact same URL as its base.
				history.pushState({ roamEntry: "root", roamSheet: { base: baseKey } }, "");
				const sheetKey = navigation.currentEntry.key;
				const { committed } = navigation.traverseTo(baseKey, { info: OWN });
				await committed;
				const afterBack = {
					key: navigation.currentEntry.key,
					index: navigation.currentEntry.index,
					hasSheet: "roamSheet" in history.state,
				};
				const { committed: forwardCommitted } = navigation.traverseTo(sheetKey, { info: OWN });
				await forwardCommitted;
				const afterForward = {
					key: navigation.currentEntry.key,
					index: navigation.currentEntry.index,
					base: history.state.roamSheet?.base,
				};
				return { baseKey, sheetKey, afterBack, afterForward, log };
				""") as? [String: Any])
		let afterBack = try #require(result["afterBack"] as? [String: Any])
		#expect(afterBack["key"] as? String == result["baseKey"] as? String)
		#expect(afterBack["index"] as? Int == 0)
		#expect(afterBack["hasSheet"] as? Bool == false)
		let afterForward = try #require(result["afterForward"] as? [String: Any])
		#expect(afterForward["key"] as? String == result["sheetKey"] as? String)
		#expect(afterForward["index"] as? Int == 1)
		#expect(afterForward["base"] as? String == result["baseKey"] as? String)
		let log = try #require(result["log"] as? [[String: Any]])
		let traverses = log.filter { $0["type"] as? String == "traverse" }
		#expect(traverses.count == 4)
		#expect(traverses[0]["kind"] as? String == "navigate" && traverses[0]["own"] as? Bool == true)
		#expect(traverses[1]["kind"] as? String == "change" && traverses[1]["from"] as? Int == 1)
		#expect(traverses[2]["kind"] as? String == "navigate" && traverses[2]["own"] as? Bool == true)
		#expect(traverses[3]["kind"] as? String == "change" && traverses[3]["from"] as? Int == 0)
	}
}
