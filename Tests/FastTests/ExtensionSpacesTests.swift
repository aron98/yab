import AppKit
import Foundation
import Network
import SwiftUI
import Testing
import WebKit
@testable import Fast

private typealias Tab = Fast.Tab

/// An extension on in some Spaces and off in the others (#1440): a real one,
/// loaded in the sign-in two Spaces share, on real pages of both.
@MainActor
@Suite(.serialized, .spacesListAlone)
struct ExtensionSpacesTests {
    @MainActor private final class World {
        let work = Space(id: UUID(), name: "Work", icon: "💼", ownSignIns: false)
        let home = Space(id: UUID(), name: "Home", icon: "🏡", ownSignIns: false)
        let owner = Extensions.shared
        /// 1Password's id, so the sign-in boxes can be asked about too.
        let id = PasswordManagers.onePassword
        let browser: Browser
        private let site = PlainSite()
        private let front = Extensions.shared.browser
        private let savedSpaces = Store.settings.object(forKey: "spaces")
        private let savedList = try? Data(contentsOf: Store.file("spaces.json"))
        private let staged = FileManager.default.temporaryDirectory.appendingPathComponent("extension-spaces-\(UUID())", isDirectory: true)

        init() {
            Spaces.write([Space(id: Space.firstID, name: "Personal", icon: "🏠", ownSignIns: false), work, home])
            browser = Browser(windowID: UUID())
            browser.lay([])
            browser.activeID = nil
            browser.prefs.usesSpaces = true
            Store.settings.set(true, forKey: "spaces")
            browser.switchSpace(to: work.id)
            owner.follow(browser)
            owner.browser = browser
        }

        func install() async throws {
            _ = NSApplication.shared
            try await site.start()
            let files = FileManager.default
            try files.createDirectory(at: staged, withIntermediateDirectories: true)
            try files.createDirectory(at: Extensions.folder, withIntermediateDirectories: true)
            let manifest: [String: Any] = [
                "manifest_version": 3, "name": "Marks", "version": "1.0", "permissions": ["tabs", "scripting"], "host_permissions": ["*://*/*"],
                "action": ["default_title": "Marks"],
                "content_scripts": [["matches": ["*://*/*"], "js": ["own.js"], "css": ["own.css"], "run_at": "document_start"],
                                    ["matches": ["*://*/*"], "js": ["main.js"], "world": "MAIN", "run_at": "document_start"]]]
            try JSONSerialization.data(withJSONObject: manifest).write(to: staged.appendingPathComponent("manifest.json"))
            try Data("document.documentElement.setAttribute('data-own', 'yes')".utf8).write(to: staged.appendingPathComponent("own.js"))
            try Data("document.documentElement.setAttribute('data-main', 'yes')".utf8).write(to: staged.appendingPathComponent("main.js"))
            try Data("html { outline-width: 7px !important; outline-style: solid !important }".utf8).write(to: staged.appendingPathComponent("own.css"))
            let grants = Extensions.grants(try await WKWebExtension(resourceBaseURL: staged), in: staged)
            try #require(try await owner.admit(staged, as: id, fromStore: false, finalFolder: Extensions.folder(for: id), confirm: false, quiet: true,
                                               synced: .init(enabled: true, pinned: true, allowed: grants)))
            // WebKit hands its scripts to pages a moment after it loads.
            _ = try await Loaded.until(10) { [self] in !self.freshScripts().isEmpty }
        }

        private func freshScripts() -> [WKUserScript] {
            let made = WKWebViewConfiguration()
            made.webExtensionController = owner.controller
            return WKWebView(frame: .zero, configuration: made).configuration.userContentController.userScripts.map { $0 }
        }

        /// A page in the Space on screen.
        func page(_ name: String) -> Tab {
            let tab = Tab(configuration: Web.configuration(store: Spaces.store(for: browser.spaceID)), factory: .webKitOnly)
            browser.prepare(tab)
            browser.lay(browser.tabs + [tab])
            browser.activeID = tab.id
            return tab
        }

        /// Gone to a page as a person goes to one, and what is on it.
        func visit(_ tab: Tab) async throws -> [String] {
            let url = try #require(URL(string: "http://127.0.0.1:\(site.port)/\(UUID())"))
            tab.go(to: url)
            let web = try #require(tab.webKitOnly("ExtensionSpacesTests"))
            let there = try await Loaded.until(10) { web.url == url && !web.isLoading }
            try #require(there)
            return try await marks(tab)
        }

        /// The page as Yab loads it again by itself, until it is so.
        func becomes(_ wanted: [String], _ tab: Tab) async throws -> Bool {
            try await Loaded.until(10) { ((try? await self.marks(tab)) ?? ["?"]) == wanted }
        }

        func marks(_ tab: Tab) async throws -> [String] {
            let web = try #require(tab.webKitOnly("ExtensionSpacesTests"))
            let js = """
            [document.title === 'page' ? '' : 'no page', document.documentElement.dataset.own && 'own', document.documentElement.dataset.main && 'main',
             getComputedStyle(document.documentElement).outlineWidth === '7px' && 'style'].filter(Boolean).join()
            """
            return (try await web.evaluateJavaScript(js) as? String ?? "?").split(separator: ",").map(String.init)
        }

        func close() {
            site.stop()
            owner.remove(id)
            owner.unfollow(browser)
            for tab in browser.tabs + browser.parkedTabs { tab.close() }
            browser.letGo()
            owner.browser = front
            Store.settings.set(savedSpaces, forKey: "spaces")
            if let savedList { try? savedList.write(to: Store.file("spaces.json")) } else { try? FileManager.default.removeItem(at: Store.file("spaces.json")) }
            for space in [work.id, home.id] {
                Spaces.sharing.remove(space)
                Spaces.pageCounts[space] = nil
                if let window = browser.windowID {
                    try? FileManager.default.removeItem(at: Store.file("session-window-\(window.uuidString)-\(space.uuidString).json"))
                }
            }
            if let window = browser.windowID {
                try? FileManager.default.removeItem(at: Store.file("session-window-\(window.uuidString).json"))
                Store.settings.removeObject(forKey: "window.\(window.uuidString).space")
            }
            try? FileManager.default.removeItem(at: staged)
        }
    }

    private func world(_ body: (World) async throws -> Void) async throws {
        try #require(Store.testing)
        let world = World()
        defer { world.close() }
        try await world.install()
        try await body(world)
    }

    @Test func itsScriptsAndStylesStayOffTheOtherSpacesPages() async throws {
        try await world { w in
            let work = w.page("work")
            let seen1 = try await w.visit(work)
            #expect(seen1 == ["own", "main", "style"])
            w.browser.switchSpace(to: w.home.id)
            let home = w.page("home")
            let seen2 = try await w.visit(home)
            #expect(seen2 == ["own", "main", "style"])

            // The page in front is loaded again without it, the other left as it is.
            w.owner.setPickedSpaces([w.work.id], for: w.id)
            let left = try await w.becomes([], home)
            #expect(left)
            let seen3 = try await w.visit(home)
            #expect(seen3 == [])
            let seen4 = try await w.visit(home)
            #expect(seen4 == [])
            let seen5 = try await w.visit(work)
            #expect(seen5 == ["own", "main", "style"])

            // Back on: loaded again with all of it, and so is the next page.
            w.owner.setPickedSpaces(nil, for: w.id)
            let back = try await w.becomes(["own", "main", "style"], home)
            #expect(back)
            let seen6 = try await w.visit(home)
            #expect(seen6 == ["own", "main", "style"])
        }
    }

    // WebKit runs scripts it adds late on every open page at once.
    @Test func aScriptAddedLateCannotReachAPageItIsOffOn() async throws {
        try await world { w in
            w.owner.setPickedSpaces([w.home.id], for: w.id)
            let work = w.page("work")
            let seen7 = try await w.visit(work)
            #expect(seen7 == [])
            w.browser.switchSpace(to: w.home.id)
            let home = w.page("home")
            let seen8 = try await w.visit(home)
            #expect(seen8 == ["own", "main", "style"])
            w.owner.setAccess(w.id, .click)
            let seen9 = try await w.visit(home)
            #expect(seen9 == [])
            w.owner.setAccess(w.id, .asked)
            // On the page it is on for, late as it is; then the other has had it too.
            let came = try await Loaded.until(10) { ((try? await w.marks(home)) ?? []).contains("own") }
            #expect(came)
            let there = try await w.marks(work)
            #expect(!there.contains("own"))
            let seen10 = try await w.visit(work)
            #expect(seen10 == [])
        }
    }

    @Test func aTabMovedToAnotherSpaceHasThatSpacesExtensions() async throws {
        try await world { w in
            w.owner.setPickedSpaces([w.work.id], for: w.id)
            let tab = w.page("moves"), stays = w.page("stays")
            let seen11 = try await w.visit(tab)
            #expect(seen11 == ["own", "main", "style"])
            #expect(w.owner.runs(w.id, on: tab))
            try #require(w.browser.moveTabs([tab], to: w.home.id, say: false, step: false) != nil)
            #expect(!w.owner.runs(w.id, on: tab))
            #expect(w.owner.runs(w.id, on: stays))
            let seen12 = try await w.visit(tab)
            #expect(seen12 == [])
        }
    }

    @Test func itsButtonMenuAndTabsAreGoneWhereItIsOff() async throws {
        try await world { w in
            let work = w.page("work")
            _ = try await w.visit(work)
            let context = try #require(w.owner.contexts[w.id])
            let window = try #require(w.owner.window(of: work)), adapter = w.owner.adapter(for: work)
            #expect(w.owner.buttons.map(\.id) == [w.id])
            #expect(window.tabs(for: context).count == 1 && adapter.webView(for: context) != nil)

            w.owner.setPickedSpaces([w.home.id], for: w.id)
            #expect(w.owner.buttons.isEmpty)
            #expect(w.owner.buttons(in: .space(w.home.id)).map(\.id) == [w.id])
            #expect(window.tabs(for: context).isEmpty && window.activeTab(for: context) == nil)
            #expect(adapter.webView(for: context) == nil && adapter.url(for: context) == nil && adapter.title(for: context) == nil)
            #expect(w.owner.menuItems(for: work).isEmpty)
            // Installed and on all the same.
            #expect(w.owner.installed.first { $0.id == w.id }?.enabled == true)
        }
    }

    // Where a manager is off, Yab fills and saves (docs/password-manager-fields.md).
    @Test func aManagersBoxesAreYabsWhereItIsOff() async throws {
        try await world { w in
            let work = w.page("work")
            _ = try await w.visit(work)
            try #require(PasswordManagers.fieldOwner(on: work)?.id == w.id)
            w.owner.setPickedSpaces([w.home.id], for: w.id)
            #expect(PasswordManagers.fieldOwner(on: work) == nil)
            #expect(PasswordManagers.savingManager(on: work) == nil)
            w.owner.setPickedSpaces([w.work.id], for: w.id)
            #expect(PasswordManagers.fieldOwner(on: work)?.id == w.id)
            // Both settings hold: its Space lets it, its sites don't.
            w.owner.setAccess(w.id, .click)
            #expect(PasswordManagers.fieldOwner(on: work) == nil)
        }
    }

    private static let turnOff = "Turn Off in This Space"

    private func buttonMenu(_ w: World) -> NSMenu {
        let menu = NSHostingMenu(rootView: ExtensionActions(id: w.id, name: "Marks", extensions: w.owner))
        menu.update()
        return menu
    }

    // The menu as a right click on its button builds it, its row chosen.
    @Test func itsButtonsMenuTurnsItOffInThisSpaceAndUndoBringsItBack() async throws {
        try await world { w in
            let work = w.page("work")
            _ = try await w.visit(work)
            let menu = buttonMenu(w)
            let at = menu.indexOfItem(withTitle: Self.turnOff)
            try #require(at >= 0)
            menu.performActionForItem(at: at)
            let off = try await w.becomes([], work)
            #expect(off)
            #expect(!w.owner.runs(w.id, in: .space(w.work.id)) && w.owner.runs(w.id, in: .space(w.home.id)))
            #expect(w.owner.buttons.isEmpty)
            #expect(buttonMenu(w).indexOfItem(withTitle: Self.turnOff) == -1)
            #expect(w.browser.toaster.words == "Marks is off in Work")
            let undo = w.browser.toaster.undo
            #expect(undo != nil)
            undo?()
            #expect(w.owner.pickedSpaces(w.id) == nil)
            let back = try await w.becomes(["own", "main", "style"], work)
            #expect(back)
        }
    }

    @Test func theSettingSaysWhichSpaces() async throws {
        try await world { w in
            let owner = w.owner, id = w.id
            #expect(owner.spacesToPick(in: w.browser).map(\.id) == [Space.firstID, w.work.id, w.home.id])
            #expect(owner.runs(id, in: .elsewhere) && owner.runs(id, in: .shared))
            owner.setOn(false, id, in: w.work.id, of: owner.spacesToPick(in: w.browser))
            #expect(owner.pickedSpaces(id) == [Space.firstID, w.home.id])
            #expect(!owner.runs(id, in: .space(w.work.id)) && owner.runs(id, in: .space(w.home.id)))
            // A Space made later is off, a pin shared by all is off, a private window is off.
            #expect(!owner.runs(id, in: .space(UUID())) && !owner.runs(id, in: .shared) && !owner.runs(id, in: .elsewhere))
            owner.setOn(true, id, in: w.work.id, of: owner.spacesToPick(in: w.browser))
            #expect(owner.runs(id, in: .shared))
            // Kept across launches, and gone with the extension.
            owner.spacePicks = [:]
            #expect(owner.pickedSpaces(id)?.count == 3)
            Store.settings.set(false, forKey: "spaces")
            owner.setPickedSpaces([], for: id)
            #expect(owner.runs(id, in: .space(w.work.id)))
            owner.remove(id)
            #expect(owner.pickedSpaces(id) == nil)
        }
    }
}

/// One plain page at every address, on this Mac alone.
private final class PlainSite: @unchecked Sendable {
    private let listener = try! NWListener(using: .tcp, on: .any)
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    func start() async throws {
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let body = "<!doctype html><title>page</title><p>text</p>"
                let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        for _ in 0..<100 where port == 0 { try await Task.sleep(for: .milliseconds(20)) }
    }

    func stop() { listener.cancel() }
}
