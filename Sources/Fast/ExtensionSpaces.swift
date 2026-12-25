import AppKit
import WebKit

// An extension on in some Spaces and off in the others (#1440).
//
// Spaces that share sign-ins share one list of extensions and one WebKit
// controller (ExtensionSignIns.swift), and WebKit runs an extension on every
// page of its controller. So a Space an extension is off in is kept from it
// in two ways: WebKit is told of no tab there when it asks for that
// extension (ExtensionTab, ExtensionWindow), and what the extension put on
// the page is taken off it as the page loads (`fit`).

/// Which Space a tab is in, as far as extensions go.
enum ExtensionPlace: Equatable {
    case space(UUID)
    /// A pin shared by Spaces: the same page in all of them, so an extension
    /// runs on it only if it is on in every one.
    case shared
    /// Mail, a private window, a page in no window yet.
    case elsewhere
}

/// What was taken off a page, kept by its controller for as long as that is.
@MainActor
enum ExtensionsOff {
    private final class Box { var ids: Set<String>; init(_ ids: Set<String>) { self.ids = ids } }
    private static let pages = NSMapTable<WKUserContentController, Box>.weakToStrongObjects()

    static func ids(on page: WKUserContentController) -> Set<String> { pages.object(forKey: page)?.ids ?? [] }

    static func set(_ ids: Set<String>, on page: WKUserContentController) {
        if ids.isEmpty { pages.removeObject(forKey: page) } else { pages.setObject(Box(ids), forKey: page) }
    }

    /// Whether any page has something taken off, so the rest cost nothing.
    static var any: Bool { pages.count > 0 }
}

@available(macOS 15.4, *)
extension Extensions {
    private static var usesSpaces: Bool { Store.settings.bool(forKey: "spaces") }

    private func spacesKey(_ id: String) -> String { kept("extensions.spaces." + id) }

    // MARK: the setting

    /// The only Spaces it is on in, or nil for all of them. Of this sign-in:
    /// another's extensions are another list.
    func pickedSpaces(_ id: String) -> Set<UUID>? {
        if let known = spacePicks[id] { return known }
        let read = Store.settings.stringArray(forKey: spacesKey(id)).map { Set($0.compactMap(UUID.init(uuidString:))) }
        spacePicks[id] = .some(read)
        return read
    }

    func setPickedSpaces(_ picked: Set<UUID>?, for id: String) {
        guard picked != pickedSpaces(id) else { return }
        if let picked { Store.settings.set(picked.map(\.uuidString).sorted(), forKey: spacesKey(id)) }
        else { Store.settings.removeObject(forKey: spacesKey(id)) }
        spacePicks[id] = .some(picked)
        forgetListings()
        objectWillChange.send()
        actionsChanged += 1
        Extensions.listsChanged.send()
        if ExtensionPopup.shared.extensionID == id, !runs(id, in: frontPlace) { ExtensionPopup.shared.close() }
        settleSpaces()
    }

    func forgetPickedSpaces(_ id: String) {
        Store.settings.removeObject(forKey: spacesKey(id))
        spacePicks[id] = nil
    }

    /// The Spaces there are to choose between: this sign-in's.
    func spacesToPick(in browser: Browser?) -> [Space] {
        guard Extensions.usesSpaces, let browser else { return [] }
        return browser.spaces.filter { $0.id != Space.mailID && Extensions.signIn(of: $0.id) == signIn }
    }

    func setOn(_ on: Bool, _ id: String, in space: UUID, of spaces: [Space]) {
        var picked = pickedSpaces(id) ?? Set(spaces.map(\.id))
        if on { picked.insert(space) } else { picked.remove(space) }
        setPickedSpaces(picked, for: id)
    }

    /// From its button's menu: the button goes with it, so the corner says
    /// where, with the way back.
    func turnOff(_ id: String, name: String, in space: UUID, of spaces: [Space]) {
        let before = pickedSpaces(id), browser = front
        ExtensionPanel.shared.close()
        setOn(false, id, in: space, of: spaces)
        guard let place = spaces.first(where: { $0.id == space }) else { return }
        browser?.toaster.pop("\(name) is off in \(place.name)", undo: { [weak self] in self?.setPickedSpaces(before, for: id) })
    }

    // MARK: where it runs

    func runs(_ id: String, in place: ExtensionPlace) -> Bool {
        guard let picked = pickedSpaces(id), Extensions.usesSpaces else { return true }
        switch place {
        case .space(let space): return picked.contains(space)
        case .shared: return spacesToPick(in: browser).allSatisfy { picked.contains($0.id) }
        case .elsewhere: return false
        }
    }

    func runs(_ id: String, on tab: Tab) -> Bool {
        guard pickedSpaces(id) != nil else { return true }
        // Its own page (its options), wherever that is open.
        if let url = tab.address, url.scheme == Extensions.scheme, url.host() == id { return true }
        return runs(id, in: Extensions.place(of: tab))
    }

    /// The same as WebKit asks it, many times for every tab: each tab's place
    /// found once and kept as long as the windows' lists are (`listing`).
    func told(_ id: String, of tab: Tab) -> Bool {
        guard pickedSpaces(id) != nil else { return true }
        if let url = tab.address, url.scheme == Extensions.scheme, url.host() == id { return true }
        if let known = listedPlaces[tab.id] { return runs(id, in: known) }
        let place = Extensions.place(of: tab)
        listedPlaces[tab.id] = place
        keepListings()
        return runs(id, in: place)
    }

    /// Every window's, and those an extension list follows that aren't among
    /// them yet: a window being opened tells its extensions first.
    private static var everyBrowser: [Browser] {
        var found = BrowserWindows.shared.browsers
        for browser in all.flatMap(\.followed) where !found.contains(where: { $0 === browser }) { found.append(browser) }
        return found
    }

    static func place(of tab: Tab) -> ExtensionPlace {
        if tab.everywhere != nil { return .shared }
        func named(_ id: UUID, in browser: Browser) -> ExtensionPlace {
            browser.windowPurpose == .normal && browser.spaces.contains { $0.id == id } ? .space(id) : .elsewhere
        }
        for browser in everyBrowser {
            if let id = browser.spaceHolding(tab) { return id == Space.pinsID ? .shared : named(id, in: browser) }
            // A peek, or a link's small window: the Space it was opened over.
            if browser.peeking === tab || browser.outside.contains(where: { $0 === tab }) { return named(browser.spaceID, in: browser) }
        }
        // Being opened, and not in a row yet.
        return (tab.delegate as? Browser).map { named($0.spaceID, in: $0) } ?? .elsewhere
    }

    /// What a window shows: its tab in front, or the Space with none there.
    func place(shown browser: Browser?, space: UUID? = nil, tab: Tab? = nil) -> ExtensionPlace {
        guard let browser else { return .elsewhere }
        if (tab ?? (space == nil ? frontTab(in: browser) : nil))?.everywhere != nil { return .shared }
        let id = space ?? browser.spaceID
        return browser.windowPurpose == .normal && browser.spaces.contains { $0.id == id } ? .space(id) : .elsewhere
    }

    /// Where a button is pressed and a key is heard.
    var frontPlace: ExtensionPlace {
        if let link = LinkWindow.inFront { return Extensions.place(of: link.tab) }
        return place(shown: front)
    }

    // MARK: its pages

    /// The page's extensions as its Space has them, for its next document.
    /// Answers those that changed.
    @discardableResult
    func fit(_ tab: Tab) -> Set<String> {
        guard seen(tab), let web = tab.webKitOnly("Extensions by Space", build: false),
              web.configuration.webExtensionController === controller else { return [] }
        let page = web.configuration.userContentController
        let was = ExtensionsOff.ids(on: page)
        // One that is off everywhere too: turned on, WebKit puts it on every
        // page already open.
        let off = Set(installed.filter { !runs($0.id, on: tab) }.map(\.id))
        guard !off.isEmpty || !was.isEmpty else { return [] }
        ExtensionsOff.set(off, on: page)
        // Those off before too: WebKit puts a script an extension registers,
        // or one of a site just allowed, on every page there is.
        for id in off {
            ExtensionPageParts.take(id, off: page)
            ExtensionPageParts.guardWorld(of: id, on: page)
        }
        let back = was.subtracting(off)
        if !back.isEmpty {
            let fresh = freshPage(like: web)
            // Alive until copied: WebKit empties a page's controller with it.
            withExtendedLifetime(fresh) {
                for id in back {
                    ExtensionPageParts.take(id, off: page)
                    ExtensionPageParts.give(id, from: fresh.configuration.userContentController, to: page)
                    ExtensionRules.drop(page, id, off: false)
                }
            }
        }
        return off.symmetricDifference(was)
    }

    /// A page made now has every script and style the extensions have now.
    private func freshPage(like web: WKWebView) -> WKWebView {
        let made = WKWebViewConfiguration()
        made.websiteDataStore = web.configuration.websiteDataStore
        made.webExtensionController = controller
        return WKWebView(frame: .zero, configuration: made)
    }

    /// Asked as a page goes somewhere, by the navigation's own view.
    static func fit(_ web: WKWebView) {
        guard ExtensionsOff.any || all.contains(where: { $0.limitsSpaces }) else { return }
        for browser in everyBrowser {
            let tabs = browser.tabs + browser.parkedTabs + browser.outside + [browser.peeking].compactMap { $0 }
            guard let tab = tabs.first(where: { $0.webKitOnly("Extensions by Space", build: false) === web }) else { continue }
            of(tab: tab).fit(tab)
            return
        }
    }

    private var limitsSpaces: Bool { installed.contains { pickedSpaces($0.id) != nil } }

    /// Every page fitted after the setting changed or a tab changed Spaces.
    /// A script already running stays until its page loads again, so a page
    /// an extension came to or left is loaded again: the ones in front now,
    /// the others when next looked at.
    func settleSpaces() {
        guard limitsSpaces || ExtensionsOff.any else { return }
        for browser in Extensions.everyBrowser {
            let front = Set([browser.active, browser.peeking].compactMap { $0?.id })
            for tab in browser.tabs + browser.parkedTabs + browser.outside {
                let changed = fit(tab)
                guard let url = tab.address, changed.contains(where: { actsOn(url, $0) }) else { continue }
                tab.extensionsChanged = true
                if front.contains(tab.id) || browser.outside.contains(where: { $0 === tab }) { tab.reloadForExtensions() }
            }
        }
    }

    private func actsOn(_ url: URL, _ id: String) -> Bool {
        guard ExtensionLaunch.actsOnPages(in: Extensions.folder(for: id)) else { return false }
        // Not loaded: nothing of it is on the page.
        return contexts[id]?.hasAccess(to: url) ?? false
    }
}

extension Tab {
    /// Loaded again for an extension that came or went with its Space,
    /// unless that would lose something typed or cut off what is playing:
    /// such a page follows when it next loads.
    func reloadForExtensions() {
        guard extensionsChanged else { return }
        extensionsChanged = false
        guard !noisy, !isBlank, pending == nil else { return }
        unsaved { [weak self] typed in
            guard !typed, let self, !self.gone else { return }
            self.reload()
        }
    }
}

/// An extension's scripts and styles on one page. WebKit has no call to keep
/// an extension off a page, so they are taken from the page's own controller,
/// where WebKit puts them, through selectors asked for before they are used.
@available(macOS 15.4, *)
@MainActor
enum ExtensionPageParts {
    /// The world WebKit runs an extension's scripts in.
    static func world(of id: String) -> WKContentWorld { .world(name: "WebExtension-" + id) }

    private static func world(of part: NSObject) -> WKContentWorld? {
        guard part.responds(to: NSSelectorFromString("_contentWorld")) else { return nil }
        return part.value(forKey: "_contentWorld") as? WKContentWorld
    }

    private static func call(_ name: String, on page: WKUserContentController, _ argument: Any) {
        let selector = NSSelectorFromString(name)
        if page.responds(to: selector) { page.perform(selector, with: argument) }
    }

    private static func sheets(on page: WKUserContentController) -> [NSObject] {
        guard page.responds(to: NSSelectorFromString("_userStyleSheets")) else { return [] }
        // Live, as `userScripts` is.
        return (page.value(forKey: "_userStyleSheets") as? [NSObject] ?? []).map { $0 }
    }

    /// Scripts it runs in the page's own world, told from Yab's and other
    /// extensions' by their text, which is a file of the extension's.
    private static func mainScripts(of id: String, on page: WKUserContentController) -> [WKUserScript] {
        // `userScripts` is live: read whole before anything is taken out.
        let scripts = page.userScripts.map { $0 }.filter { world(of: $0) === WKContentWorld.page }
        guard !scripts.isEmpty else { return [] }
        let files = scriptFiles(of: id)
        return scripts.filter { script in
            guard let same = files[script.source.utf8.count] else { return false }
            let source = Data(script.source.utf8)
            return same.contains { (try? Data(contentsOf: $0)) == source }
        }
    }

    private static var files: [String: (folder: Date?, bySize: [Int: [URL]])] = [:]

    private static func scriptFiles(of id: String) -> [Int: [URL]] {
        let folder = Extensions.folder(for: id)
        let manifest = folder.appendingPathComponent("manifest.json")
        let stamp = (try? FileManager.default.attributesOfItem(atPath: manifest.path))?[.modificationDate] as? Date
        if let known = files[id], known.folder == stamp { return known.bySize }
        var bySize: [Int: [URL]] = [:]
        let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        while let file = walk?.nextObject() as? URL {
            guard ["js", "mjs"].contains(file.pathExtension.lowercased()),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            bySize[size, default: []].append(file)
        }
        files[id] = (stamp, bySize)
        return bySize
    }

    static func take(_ id: String, off page: WKUserContentController) {
        let main = mainScripts(of: id, on: page)
        call("_removeAllUserScriptsAssociatedWithContentWorld:", on: page, world(of: id))
        call("_removeAllUserStyleSheetsAssociatedWithContentWorld:", on: page, world(of: id))
        for script in main { call("_removeUserScript:", on: page, script) }
        // WebKit names an extension's rule list by its id.
        call("_removeUserContentFilter:", on: page, id)
    }

    static func give(_ id: String, from fresh: WKUserContentController, to page: WKUserContentController) {
        let own = world(of: id)
        for script in fresh.userScripts.map({ $0 }).filter({ world(of: $0) === own }) + mainScripts(of: id, on: fresh) { page.addUserScript(script) }
        // A style doesn't say whose it is: its own are those that go from
        // the fresh page with its world.
        let before = sheets(on: fresh)
        call("_removeAllUserStyleSheetsAssociatedWithContentWorld:", on: fresh, own)
        let after = Set(sheets(on: fresh).map(ObjectIdentifier.init))
        for sheet in before where !after.contains(ObjectIdentifier(sheet)) { call("_addUserStyleSheet:", on: page, sheet) }
    }

    /// WebKit adds an extension's scripts to every open page at once when it
    /// loads, updates or registers one, and runs them there and then. This
    /// runs first in the extension's world on a page of a Space it is off in
    /// and leaves that world no way to the page: each world has DOM classes
    /// of its own, so the page's and Yab's stay as they are.
    static func guardWorld(of id: String, on page: WKUserContentController) {
        page.addUserScript(WKUserScript(source: guardSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world(of: id)))
    }

    static let guardSource = """
    (() => {
      const drop = (from) => { for (const key of Reflect.ownKeys(from)) { try { delete from[key] } catch (_) {} } };
      for (const name of ["HTMLInputElement", "HTMLTextAreaElement", "HTMLSelectElement", "HTMLFormElement", "HTMLElement", "HTMLDocument",
                          "Element", "ShadowRoot", "DocumentFragment", "CharacterData", "Document", "Node", "Range", "Selection",
                          "MutationObserver", "XMLHttpRequest", "EventTarget"]) {
        const made = globalThis[name];
        if (made && made.prototype) drop(made.prototype);
      }
      for (const name of ["fetch", "XMLHttpRequest", "MutationObserver", "WebSocket", "open", "getSelection", "getComputedStyle", "postMessage"]) {
        try { delete globalThis[name] } catch (_) {}
      }
    })();
    """
}
