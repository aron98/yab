import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// A manager's extension has a page's sign-in boxes only where its site
/// access lets it run (#1437, docs/password-manager-fields.md). A real loaded
/// extension under 1Password's id, its access changed as Settings does.
@MainActor
@Suite(.serialized)
struct PasswordManagerSiteAccessTests {
    typealias M = PasswordManagers

    private func withManager(scripts: Int = 0, _ body: (Extensions, String) async throws -> Void) async throws {
        try #require(Store.testing)
        _ = NSApplication.shared
        let id = M.onePassword, owner = Extensions.here
        try #require(M.installed(id) == nil)
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("manager-access-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: Extensions.folder, withIntermediateDirectories: true)
        var manifest: [String: Any] = ["manifest_version": 3, "name": "Manager", "version": "1.0",
                                       "permissions": ["activeTab"], "host_permissions": ["*://*/*"]]
        if scripts > 0 {
            let files = (0..<scripts).map { "s\($0).js" }
            for file in files { try Data("void 0".utf8).write(to: staged.appendingPathComponent(file)) }
            manifest["content_scripts"] = [["matches": ["*://*/*"], "js": files]]
        }
        try JSONSerialization.data(withJSONObject: manifest).write(to: staged.appendingPathComponent("manifest.json"))
        let keys = ["access", "allowed", "blocked"].map { "extensions.\($0).\(id)" }
        defer {
            owner.remove(id)
            for key in keys { Store.settings.removeObject(forKey: key) }
            try? FileManager.default.removeItem(at: staged)
        }
        let grants = Extensions.grants(try await WKWebExtension(resourceBaseURL: staged), in: staged)
        let loaded = try await owner.admit(staged, as: id, fromStore: false, finalFolder: Extensions.folder(for: id),
                                           confirm: false, quiet: true,
                                           synced: .init(enabled: true, pinned: false, allowed: grants))
        try #require(loaded)
        try #require(M.installed(id)?.enabled == true)
        try await body(owner, id)
    }

    private func page(_ address: String) -> Tab {
        let tab = Tab(bench: true, engine: .webKit)
        tab.restore(url: URL(string: address)!, title: "Sign in")
        return tab
    }

    @Test func aManagerHasTheBoxesOnlyWhereItRuns() async throws {
        try await withManager { owner, id in
            let work = page("https://login.work.example/"), home = page("https://home.example/")
            defer { work.close(); home.close() }
            #expect(M.fieldOwner(on: work)?.id == id)
            #expect(M.fieldOwner(on: home)?.id == id)

            // On specific sites, none chosen: only its toolbar button.
            owner.setAccess(id, .sites)
            #expect(M.fieldOwner(on: work) == nil)
            // A chosen site takes in everything under it, and no other.
            owner.allow("work.example", for: id)
            #expect(M.fieldOwner(on: work)?.id == id)
            #expect(M.fieldOwner(on: home) == nil)

            owner.setAccess(id, .click)
            #expect(M.fieldOwner(on: work) == nil)
            #expect(M.fieldOwner(on: home) == nil)

            owner.setAccess(id, .asked)
            owner.block("home.example", for: id)
            #expect(M.fieldOwner(on: work)?.id == id)
            #expect(M.fieldOwner(on: home) == nil)
        }
    }

    // Who saves follows the same sites, and so does Settings' switch.
    @Test func aManagerSavesOnlyWhereItRuns() async throws {
        try await withManager { owner, id in
            let prefs = Preferences(), work = page("https://work.example/"), home = page("https://home.example/")
            defer { work.close(); home.close() }
            let before = prefs.usesYabPasswords
            prefs.usesYabPasswords = true
            defer { prefs.usesYabPasswords = before }
            #expect(!prefs.passwordSource.yabSaves && !prefs.passwordSource(on: home).yabSaves)

            owner.setAccess(id, .sites)
            owner.allow("work.example", for: id)
            #expect(prefs.passwordSource(on: work).saver == id)
            #expect(prefs.passwordSource(on: home).yabSaves && prefs.passwordSource(on: home).yabFillsAlone)
            // A sign-in in another site's frame goes by the frame's site.
            #expect(prefs.passwordSource(on: home, host: "login.work.example").saver == id)
            #expect(M.fieldOwner(on: home, host: "login.work.example")?.id == id)
            #expect(prefs.passwordSource.offerSwitch(saves: true).enabled)
        }
    }

    @Test func cardBoxesFollowSiteAccess() async throws {
        try await withManager { owner, id in
            let home = page("https://home.example/")
            let saved = Extensions.settings(for: id)
            defer { home.close(); Extensions.setSettings(saved, for: id) }
            Extensions.setSettings(["privacy.services.autofillCreditCardEnabled": false], for: id)
            #expect(M.walletOwner(cards: true, on: home)?.id == id)
            owner.setAccess(id, .click)
            #expect(M.walletOwner(cards: true, on: home) == nil)
        }
    }

    @Test func aChosenSiteIsItsHostAndWhatIsUnderIt() {
        #expect(M.runs(access: .sites, allowed: ["work.example"], blocked: [], host: "Login.Work.example"))
        #expect(!M.runs(access: .sites, allowed: ["work.example"], blocked: [], host: "notwork.example"))
        #expect(!M.runs(access: .sites, allowed: ["work.example"], blocked: ["work.example"], host: "work.example"))
        #expect(!M.runs(access: .sites, allowed: ["work.example"], blocked: [], host: nil))
        #expect(M.runs(access: .asked, allowed: [], blocked: [], host: nil))
    }

    // Chosen sites past WebKit's script budget are kept in the list but not
    // granted: the extension isn't on them, so their boxes are Yab's.
    @Test func aChosenSitePastTheScriptBudgetIsYabs() async throws {
        try await withManager(scripts: 3) { owner, id in
            let hosts = (0..<120).map { "h\($0).example" }
            let first = page("https://h0.example/"), last = page("https://h119.example/")
            defer { first.close(); last.close() }
            owner.setAccess(id, .sites)
            owner.adopt(sites: hosts, for: id)
            #expect(owner.allowed(id) == hosts)
            let context = try #require(owner.contexts[id])
            try #require(context.hasAccess(to: URL(string: "https://h0.example/")!))
            try #require(!context.hasAccess(to: URL(string: "https://h119.example/")!))
            #expect(M.fieldOwner(on: first)?.id == id)
            #expect(M.fieldOwner(on: last) == nil)
            #expect(M.savingManager(on: last) == nil)
        }
    }

    // A list already up goes as the site is given to the manager, though
    // who fills in general stays Yab.
    @Test func anOpenListGoesWhenItsSiteIsGivenToTheManager() async throws {
        try await withManager { owner, id in
            let window = UUID(), browser = Browser(windowID: window), work = page("https://work.example/")
            defer {
                for tab in browser.tabs { tab.close() }
                try? FileManager.default.removeItem(at: Store.file("session-window-\(window.uuidString).json"))
            }
            browser.prepare(work)
            browser.lay(browser.tabs + [work])
            browser.activeID = work.id
            owner.setAccess(id, .sites)
            browser.passwordSourceMaybeChanged()
            let spot = CGRect(x: 10, y: 10, width: 200, height: 30)
            work.fieldSpot = spot
            work.onField?(work, spot)
            browser.suggesting = .init(tab: work.id, spot: spot, logins: [], site: "work.example")
            owner.allow("work.example", for: id)
            #expect(!browser.passwordSourceMaybeChanged())
            try await Task.sleep(for: .milliseconds(200))
            #expect(browser.suggesting == nil)
        }
    }

    // Chromium keeps a chosen site as it was spelled, "www." too.
    @Test func aSignInKeepsTheHostItWasSentFrom() async throws {
        try await withManager { owner, id in
            let tab = page("https://www.example.com/login")
            defer { tab.close() }
            owner.setAccess(id, .sites)
            owner.adopt(sites: ["www.example.com"], for: id)
            tab.sentSignIn(user: "a", password: "b")
            #expect(tab.sentFrom == "www.example.com")
            #expect(M.fieldOwner(on: tab)?.id == id)
            #expect(M.savingManager(on: tab, host: tab.sentFrom) == id)
        }
    }
}
