// A Navigation API (`window.navigation`) shim injected at document start for macOS versions whose system WebKit lacks
// the Navigation API (macOS 15; WebKit 26.2 added it in macOS 26.2). On macOS 26.2+, the script exits immediately on
// `"navigation" in window` and leaves WebKit's native implementation untouched.
//
// Covers the Navigation API surface Pi Roam's web app uses (`page-history.ts`, `route.ts`, `sheet.ts`,
// `entry-scroll.ts`, `drawer-swipe.ts`):
// - `currentEntry` and `entries()` with `key` (kept across `replaceState`), `id` (new on every push and replace),
//   `index`, `url`, `sameDocument` and `getState()`;
// - `activation` (`from` set to the entry itself on reload, else `null`);
// - `traverseTo(key, { info })`, `back`, `forward`, returning `{ committed, finished }` promises;
// - synchronous `navigate` (fired before `currentEntry` moves) and `currententrychange` (fired after, with `from`)
//   events on `history.pushState`, `history.replaceState` and `popstate` traversals.
//
// Each entry's `{ id, key }` is carried in a transparent wrapper around the value stored in `history.state`; getters on
// `History.prototype.state` and `PopStateEvent.prototype.state` unwrap it so page code always sees its own state
// unchanged, while `popstate` can identify the exact entry landed on even when consecutive entries share a URL (sheets).

import WebKit

/// Installs the `window.navigation` shim on a web view's content controller when the host WebKit lacks one.
@MainActor
enum NavigationShim {
	/// Installs the shim at document start in the page's world for the main frame.
	static func install(in controller: WKUserContentController) {
		controller.addUserScript(
			WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
	}

	/// The shim script: a no-op when `window.navigation` already exists.
	static let script = #"""
		(() => {
			if ("navigation" in window) return;

			const WRAP_KEY = "__piRoamNavShimV1";
			let seq = 0;
			const uuid = () =>
				typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
					? crypto.randomUUID()
					: `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}-${(++seq).toString(36)}`;

			const historyProto = History.prototype;
			const origPushState = historyProto.pushState;
			const origReplaceState = historyProto.replaceState;
			const origGo = historyProto.go;
			const stateDesc = Object.getOwnPropertyDescriptor(historyProto, "state");
			const origStateGetter = stateDesc && stateDesc.get;
			const popStateDesc =
				typeof PopStateEvent !== "undefined"
					? Object.getOwnPropertyDescriptor(PopStateEvent.prototype, "state")
					: undefined;
			const origPopStateGetter = popStateDesc && popStateDesc.get;

			const isWrapped = (raw) => raw !== null && typeof raw === "object" && raw[WRAP_KEY] === true;
			const unwrap = (raw) => (isWrapped(raw) ? raw.data : raw);
			const wrap = (data, entry) => ({ [WRAP_KEY]: true, id: entry.id, key: entry.key, data });

			if (origStateGetter) {
				Object.defineProperty(historyProto, "state", {
					configurable: true,
					enumerable: true,
					get() {
						return unwrap(origStateGetter.call(this));
					},
				});
			}

			if (origPopStateGetter) {
				Object.defineProperty(PopStateEvent.prototype, "state", {
					configurable: true,
					enumerable: true,
					get() {
						return unwrap(origPopStateGetter.call(this));
					},
				});
			}

			const readRawState = () => (origStateGetter ? origStateGetter.call(history) : history.state);

			const makeEntry = (key, id, index, url, sameDocument, state) => ({
				key,
				id,
				index,
				url,
				sameDocument,
				getState() {
					return state;
				},
			});

			const initialRaw = readRawState();
			const initialKey = isWrapped(initialRaw) && typeof initialRaw.key === "string" ? initialRaw.key : uuid();
			const initialId = isWrapped(initialRaw) && typeof initialRaw.id === "string" ? initialRaw.id : uuid();
			const initialEntry = makeEntry(initialKey, initialId, 0, location.href, true, undefined);
			let entries = [initialEntry];
			let currentIndex = 0;

			if (!isWrapped(initialRaw)) {
				try {
					origReplaceState.call(history, wrap(initialRaw, initialEntry), "");
				} catch {}
			}

			const navEntry =
				typeof performance !== "undefined" && typeof performance.getEntriesByType === "function"
					? performance.getEntriesByType("navigation")[0]
					: undefined;
			const isReload = navEntry && navEntry.type === "reload";
			const activation = {
				entry: initialEntry,
				from: isReload ? initialEntry : null,
				navigationType: isReload ? "reload" : "navigate",
			};

			const target = new EventTarget();
			let pendingTraversal = null;

			const fireNavigate = (navigationType, info, destination) => {
				const event = new Event("navigate");
				event.navigationType = navigationType;
				event.info = info;
				event.destination = destination;
				event.canIntercept = false;
				event.userInitiated = info === undefined;
				event.hashChange = false;
				event.formData = null;
				event.downloadRequest = null;
				target.dispatchEvent(event);
			};

			const fireCurrentEntryChange = (navigationType, from) => {
				const event = new Event("currententrychange");
				event.navigationType = navigationType;
				event.from = from;
				target.dispatchEvent(event);
			};

			const resolveUrl = (url) => {
				if (url === undefined || url === null || url === "") return location.href;
				try {
					return new URL(String(url), location.href).href;
				} catch {
					return location.href;
				}
			};

			const abortPending = () => {
				const pending = pendingTraversal;
				if (!pending) return;
				pendingTraversal = null;
				const error = new DOMException("Navigation was aborted", "AbortError");
				pending.rejectCommitted(error);
				pending.rejectFinished(error);
			};

			historyProto.pushState = function pushState(data, unused, url) {
				const prev = entries[currentIndex];
				const next = makeEntry(uuid(), uuid(), currentIndex + 1, resolveUrl(url), true, undefined);
				const wrapped = wrap(data, next);
				if (arguments.length >= 3 && url !== undefined && url !== null) {
					origPushState.call(this, wrapped, unused, url);
				} else {
					origPushState.call(this, wrapped, unused);
				}
				next.url = location.href;
				abortPending();
				fireNavigate("push", undefined, next);
				entries = entries.slice(0, currentIndex + 1);
				entries.push(next);
				currentIndex = entries.length - 1;
				fireCurrentEntryChange("push", prev);
			};

			historyProto.replaceState = function replaceState(data, unused, url) {
				const prev = entries[currentIndex];
				const next = makeEntry(prev.key, uuid(), currentIndex, resolveUrl(url), true, undefined);
				const wrapped = wrap(data, next);
				if (arguments.length >= 3 && url !== undefined && url !== null) {
					origReplaceState.call(this, wrapped, unused, url);
				} else {
					origReplaceState.call(this, wrapped, unused);
				}
				next.url = location.href;
				fireNavigate("replace", undefined, next);
				entries[currentIndex] = next;
				fireCurrentEntryChange("replace", prev);
			};

			const findEntryIndex = (raw) => {
				if (isWrapped(raw)) {
					const byId = entries.findIndex((entry) => entry.id === raw.id);
					if (byId !== -1) return byId;
					const byKey = entries.findIndex((entry) => entry.key === raw.key);
					if (byKey !== -1) return byKey;
				}
				const href = location.href;
				if (currentIndex > 0 && entries[currentIndex - 1].url === href) return currentIndex - 1;
				if (currentIndex + 1 < entries.length && entries[currentIndex + 1].url === href) return currentIndex + 1;
				return -1;
			};

			window.addEventListener(
				"popstate",
				() => {
					const prev = entries[currentIndex];
					const raw = readRawState();
					let targetIndex = findEntryIndex(raw);
					let navigationType = "traverse";
					if (targetIndex === -1) {
						navigationType = "push";
						const key = isWrapped(raw) && typeof raw.key === "string" ? raw.key : uuid();
						const id = isWrapped(raw) && typeof raw.id === "string" ? raw.id : uuid();
						const added = makeEntry(key, id, currentIndex + 1, location.href, true, undefined);
						if (!isWrapped(raw)) {
							try {
								origReplaceState.call(history, wrap(raw, added), "");
							} catch {}
						}
						abortPending();
						fireNavigate(navigationType, undefined, added);
						entries = entries.slice(0, currentIndex + 1);
						entries.push(added);
						currentIndex = entries.length - 1;
						fireCurrentEntryChange(navigationType, prev);
						return;
					}
					const landed = entries[targetIndex];
					landed.url = location.href;
					const pending = pendingTraversal;
					const matched = pending !== null && landed.key === pending.targetKey;
					if (pending !== null) pendingTraversal = null;
					fireNavigate("traverse", matched ? pending.info : undefined, landed);
					currentIndex = targetIndex;
					fireCurrentEntryChange("traverse", prev);
					if (pending !== null) {
						if (matched) {
							pending.resolveCommitted(landed);
							pending.resolveFinished(landed);
						} else {
							const error = new DOMException("Navigation was aborted", "AbortError");
							pending.rejectCommitted(error);
							pending.rejectFinished(error);
						}
					}
				},
				true,
			);

			const traverseToIndex = (targetIndex, options) => {
				if (targetIndex < 0 || targetIndex >= entries.length) {
					const error = new DOMException("Invalid navigation key", "InvalidStateError");
					const committed = Promise.reject(error);
					const finished = Promise.reject(error);
					committed.catch(() => {});
					finished.catch(() => {});
					return { committed, finished };
				}
				const targetEntry = entries[targetIndex];
				if (targetIndex === currentIndex) {
					const settled = Promise.resolve(targetEntry);
					return { committed: settled, finished: settled };
				}
				abortPending();
				let resolveCommitted;
				let rejectCommitted;
				let resolveFinished;
				let rejectFinished;
				const committed = new Promise((resolve, reject) => {
					resolveCommitted = resolve;
					rejectCommitted = reject;
				});
				const finished = new Promise((resolve, reject) => {
					resolveFinished = resolve;
					rejectFinished = reject;
				});
				const delta = targetIndex - currentIndex;
				pendingTraversal = {
					targetKey: targetEntry.key,
					info: options ? options.info : undefined,
					resolveCommitted,
					rejectCommitted,
					resolveFinished,
					rejectFinished,
				};
				origGo.call(history, delta);
				return { committed, finished };
			};

			const navigation = {
				get currentEntry() {
					return entries[currentIndex] ?? null;
				},
				get activation() {
					return activation;
				},
				get canGoBack() {
					return currentIndex > 0;
				},
				get canGoForward() {
					return currentIndex + 1 < entries.length;
				},
				entries() {
					return entries.slice();
				},
				traverseTo(key, options) {
					const targetIndex = entries.findIndex((entry) => entry.key === key);
					return traverseToIndex(targetIndex, options);
				},
				back(options) {
					return traverseToIndex(currentIndex - 1, options);
				},
				forward(options) {
					return traverseToIndex(currentIndex + 1, options);
				},
				addEventListener(type, listener, options) {
					target.addEventListener(type, listener, options);
				},
				removeEventListener(type, listener, options) {
					target.removeEventListener(type, listener, options);
				},
				dispatchEvent(event) {
					return target.dispatchEvent(event);
				},
			};

			Object.defineProperty(window, "navigation", {
				configurable: true,
				enumerable: true,
				value: navigation,
			});
		})();
		"""#
}
