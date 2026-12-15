import AppKit
import Foundation
import Observation

/// All app state. Views read it; every ccsd call happens in a detached task so the UI never blocks.
@MainActor @Observable
final class Store {
    static let shared = Store()
    enum Conn: Equatable { case starting, ok, down(String) }

    static let sorts = ["recent", "dir", "prompts", "oldest", "tags"]

    var conn: Conn = .starting
    private(set) var fetched: [Session] = []
    private(set) var tagCounts: [TagCount] = []
    var selection = Set<String>()

    /// Sessions, or every artifact Claude published across them. The search box serves both.
    enum Mode: String, CaseIterable { case sessions = "Sessions", artifacts = "Artifacts" }
    var mode = Mode.sessions { didSet { if mode != oldValue { refreshSoon() } } }
    var artDeep = false { didSet { if artDeep != oldValue { refreshSoon() } } } // also search inside the pages
    private(set) var artifactRows: [ArtifactRow] = []
    var artSelection: String?
    var artDetailsH: CGFloat = 0 // height of the details panel under the preview; 0 means the page fills the pane
    var artDragBase: CGFloat?
    var artifact: ArtifactRow? { artifactRows.first { $0.id == artSelection } }

    // Artifact sort and filters apply to the rows already fetched, so they need no refetch.
    static let artSorts = ["newest", "oldest", "title", "folder"]
    static let artKinds = ["all", "local", "web"] // web = no local file, shown through claude.ai
    var artSort = "newest"
    var artReverse = false
    var artKind = "all"
    var artDir = ""
    var artDirs: [String] { Array(Set(artifactRows.map(\.dir))).sorted() }
    var artFiltersActive: Bool { artKind != "all" || !artDir.isEmpty }
    var artifactShown: [ArtifactRow] {
        var r = artifactRows.filter { a in
            (artKind == "all" || (artKind == "web") == (a.file == nil)) && (artDir.isEmpty || a.dir == artDir)
        }
        switch artSort {
        case "oldest": r.sort { $0.at < $1.at }
        case "title": r.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case "folder": r.sort { ($0.dir, $1.at) < ($1.dir, $0.at) }
        default: r.sort { $0.at > $1.at }
        }
        return artReverse ? r.reversed() : r
    }
    func clearArtFilters() { artKind = "all"; artDir = "" }
    var flash = ""
    var busy = Set<String>() // ids with an AI call running

    // Search and filters. Changing any of them refetches.
    var query = "" { didSet { if query != oldValue { refreshSoon(after: 0.15) } } }
    var sort = "recent" { didSet { if sort != oldValue { refreshSoon() } } }
    var reverse = false { didSet { if reverse != oldValue { refreshSoon() } } }
    var tagFilter = "" { didSet { if tagFilter != oldValue { refreshSoon() } } }
    var staleOnly = false { didSet { if staleOnly != oldValue { refreshSoon() } } }
    /// "Short" sessions: at most `max` prompts, untouched for more than `days` days. Mirrors engine.StalePresets.
    static let shortPresets: [(max: Int, days: Int)] = [(2, 7), (5, 0), (10, 0), (20, 0)]
    var shortLevel = 0 { didSet { if shortLevel != oldValue && staleOnly { refreshSoon() } } }
    var shortPreset: (max: Int, days: Int) { Store.shortPresets[min(max(shortLevel, 0), Store.shortPresets.count - 1)] }
    var preOnly = false { didSet { if preOnly != oldValue { refreshSoon() } } }
    var waitOnly = false { didSet { if waitOnly != oldValue { refreshSoon() } } }
    var liveOnly = false { didSet { if liveOnly != oldValue { refreshSoon() } } }
    var forksOnly = false { didSet { if forksOnly != oldValue { refreshSoon() } } }

    // Ask / deep search results replace the list until cleared.
    private(set) var hits: [Hit]?
    private(set) var hitKind = ""
    private(set) var hitQuery = ""
    var searching = false

    // Sheets and drafts live here rather than in @State: that macro's plugin ships only with Xcode.
    var editingTags = false
    var confirmDelete = false
    var asking: AskMode?
    var tagDraft = ""
    var askDraft = ""

    enum AskMode: String, Identifiable {
        case ask, deep
        var id: String { rawValue }
        var title: String { self == .ask ? "Ask Claude" : "Deep search" }
        var hint: String {
            self == .ask ? "Describe the session you are looking for" : "Words that appear anywhere in the transcripts"
        }
    }

    // Interaction state for the brief. Kept here because @State is unavailable without Xcode.
    var hover: String?
    var collapsed = Set<String>()

    func setHover(_ key: String, _ on: Bool) {
        // Scrolling slides content under a still cursor and fires hover enter/exit on every tick; each change
        // re-renders every Clickable. Ignore those and let the next real mouse move set it.
        if NSApp.currentEvent?.type == .scrollWheel { return }
        if on { hover = key } else if hover == key { hover = nil }
    }

    func toggle(_ section: String) {
        if collapsed.contains(section) { collapsed.remove(section) } else { collapsed.insert(section) }
    }

    func copy(_ text: String, note: String = "copied") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        say("\(note): \(text.count > 60 ? String(text.prefix(60)) + "…" : text)")
    }

    /// A brief names files loosely ("client.go", "~/x/y", "make suites"). Only treat it as a path if it exists.
    func resolve(_ f: String, cwd: String) -> URL? {
        let p = (f as NSString).expandingTildeInPath
        let url = p.hasPrefix("/") ? URL(fileURLWithPath: p) : URL(fileURLWithPath: cwd).appendingPathComponent(p)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Code and config files open in Zed, not whatever app owns the extension. Folders keep the default (Finder).
    func openFile(_ f: String, cwd: String) {
        guard let u = resolve(f, cwd: cwd) else { copy(f); return }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
        let zed = URL(fileURLWithPath: "/Applications/Zed.app")
        if !isDir.boolValue, FileManager.default.fileExists(atPath: zed.path) {
            NSWorkspace.shared.open([u], withApplicationAt: zed, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(u)
        }
    }

    /// Opens the session folder in Zed, or the default app when Zed is not installed.
    func openFolderInEditor(_ dir: String) {
        let u = URL(fileURLWithPath: dir)
        let zed = URL(fileURLWithPath: "/Applications/Zed.app")
        if FileManager.default.fileExists(atPath: zed.path) {
            NSWorkspace.shared.open([u], withApplicationAt: zed, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(u)
        }
    }

    /// The rex CLI, when Rex is installed. A Finder-launched app has no shell PATH, so the install folder is used.
    static func rexCLI() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let p = home.appendingPathComponent("Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")
        return FileManager.default.isExecutableFile(atPath: p.path) ? p : nil
    }

    /// Opens a plain terminal window in dir, with no claude running.
    func openTerminalHere(_ dir: String) {
        let u = URL(fileURLWithPath: dir)
        // Rex first: its CLI opens a new tab in the folder
        if let rex = Self.rexCLI() {
            let p = Process()
            p.executableURL = rex
            p.arguments = ["window", "new", "--cwd", dir]
            do {
                try p.run()
                NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Rex.app")) // bring the new tab into view
                return
            } catch { say("rex: \(error.localizedDescription)") }
        }
        for app in ["Ghostty", "iTerm", "Utilities/Terminal"] {
            let a = URL(fileURLWithPath: "/Applications/\(app).app")
            let sys = URL(fileURLWithPath: "/System/Applications/\(app).app")
            for cand in [a, sys] where FileManager.default.fileExists(atPath: cand.path) {
                if app == "Ghostty" {
                    // Script the running Ghostty. `open -na` would start a second, windowless instance.
                    let script = """
                    tell application "Ghostty"
                        set cfg to new surface configuration
                        set initial working directory of cfg to "\(dir.replacingOccurrences(of: "\"", with: "\\\""))"
                        if (count of windows) > 0 then
                            new tab in front window with configuration cfg
                        else
                            new window with configuration cfg
                        end if
                        activate
                    end tell
                    """
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    p.arguments = ["-e", script]
                    try? p.run()
                } else {
                    NSWorkspace.shared.open([u], withApplicationAt: cand, configuration: NSWorkspace.OpenConfiguration())
                }
                return
            }
        }
        say("no terminal app found")
    }

    func reveal(_ u: URL) { NSWorkspace.shared.activateFileViewerSelecting([u]) }

    // Brief popup state for the selected session.
    var briefID: String?
    var briefText = ""
    var briefData: BriefData?
    var briefBusy = false
    var briefStale = false
    var briefAt = Date.distantPast
    private(set) var facts: [String: Facts] = [:]
    private(set) var timelines: [String: Timeline] = [:]
    /// Questions asked about a session this run. Kept in memory only.
    struct QA: Identifiable, Hashable {
        let id = UUID()
        let question: String
        var answer: String
        var failed = false
        let at = Date()
    }
    /// Merging two sessions into a new one. The pair is the two selected rows.
    struct MergePair: Identifiable { let a: Session; let b: Session; var id: String { a.id + "|" + b.id } }
    var merging: MergePair?
    var renaming: Session?
    var renameDraft = ""
    var renameBusy = false
    var mergeLead = ""
    var mergeGuidance = ""
    var mergeBusy = false
    var mergeReply: API.MergeReply?
    var mergeError = ""
    private(set) var qa: [String: [QA]] = [:]
    var qDraft: [String: String] = [:]
    var qBusy = Set<String>()
    private(set) var repos: [String: RepoState] = [:]
    private var repoAt: [String: Date] = [:]
    private(set) var prs: [String: [PRInfo]] = [:]
    /// What is being fetched for the first time, as "kind:session id". Drives the loading spinners.
    private(set) var loading = Set<String>()
    func isLoading(_ kind: String, _ id: String) -> Bool { loading.contains(kind + ":" + id) }
    private var prsAt: [String: Date] = [:]
    private(set) var resumes: [String: String] = [:] // detail-only field, fetched per selection

    private var pending: Task<Void, Never>?
    private var flashTask: Task<Void, Never>?
    private var events: Task<Void, Never>?
    private let api = Daemon.api

    var rows: [Session] {
        guard let hits else { return fetched }
        let byID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return hits.compactMap { byID[$0.id] }
    }

    func why(_ id: String) -> String? { hits?.first { $0.id == id }?.why }

    var live: [Session] { fetched.filter { $0.live != nil } }
    var waitCount: Int { fetched.filter { if let s = $0.live?.status { return s != "busy" && s != "idle" } else { return false } }.count }
    var busyCount: Int { fetched.filter { $0.live?.status == "busy" }.count }

    var single: Session? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return rows.first { $0.id == id }
    }

    var selected: [Session] { rows.filter { selection.contains($0.id) } }

    // MARK: lifecycle

    func start() {
        guard events == nil else { return }
        events = Task { [weak self] in
            while !Task.isCancelled {
                let err = await Task.detached { Daemon.ensureRunning() }.value
                guard let self else { return }
                if let err {
                    self.conn = .down(err)
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }
                await self.refresh()
                let http = UnixHTTP(path: Daemon.sock)
                let me = self
                await Task.detached {
                    try? http.events("/events") { kind in Task { @MainActor in
                        if kind == "briefs" { await me.refreshBrief() } else { await me.refresh() }
                    } }
                }.value
                self.conn = .down("lost the connection to ccsd")
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func refreshSoon(after delay: Double = 0) {
        pending?.cancel()
        pending = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            if Task.isCancelled { return }
            await self?.refresh()
        }
    }

    private func queryItems() -> [URLQueryItem] {
        var q: [URLQueryItem] = [.init(name: "sort", value: sort)]
        func add(_ k: String, _ v: String) { if !v.isEmpty { q.append(.init(name: k, value: v)) } }
        // While ask/deep results are shown, fetch the whole list and let the hits pick from it.
        if hits == nil {
            add("q", query)
            add("tag", tagFilter)
            if staleOnly { add("stale", "1"); add("max", String(shortPreset.max)); add("days", String(shortPreset.days)) }
            if preOnly { add("pre", "1") }
            if liveOnly { add("live", "1") }
            if waitOnly { add("wait", "1") }
            if forksOnly { add("forks", "1") }
        }
        if reverse { add("rev", "1") }
        return q
    }

    func refresh() async {
        let api = self.api
        let items = queryItems()
        do {
            let (s, t) = try await Task.detached { (try api.sessions(items), try api.tags()) }.value
            fetched = s
            tagCounts = t
            conn = .ok
            let ids = Set(rows.map(\.id))
            selection.formIntersection(ids)
            if mode == .artifacts {
                let q = query, deep = artDeep
                artifactRows = try await Task.detached { try api.artifacts(q, deep: deep) }.value
                if let s = artSelection, !artifactRows.contains(where: { $0.id == s }) { artSelection = nil }
            }
        } catch {
            conn = .down(error.localizedDescription)
        }
    }

    // MARK: messages

    func say(_ text: String) {
        flash = text
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.flash = "" }
        }
    }

    /// Runs a ccsd call off the main actor, reports failures, and refetches when asked.
    private func run<T: Sendable>(_ what: String, refetch: Bool = true, _ call: @escaping @Sendable (API) throws -> T) async -> T? {
        let api = self.api
        do {
            let v = try await Task.detached { try call(api) }.value
            if refetch { await refresh() }
            return v
        } catch {
            say("\(what) failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: actions

    func pin(_ ids: [String]) async {
        for id in ids { _ = await run("pin", refetch: false) { try $0.pin(id) } }
        await refresh()
    }

    /// Leaves the Artifacts mode and selects the session a page came from.
    func goToSession(_ id: String) {
        query = ""
        mode = .sessions
        selection = [id]
        Task {
            await refresh()
            if !rows.contains(where: { $0.id == id }) { say("that session is hidden by a filter") }
        }
    }

    func startRename(_ s: Session) {
        if s.live != nil { say("it is running: use /rename inside the session"); return }
        if s.stub { say("it has no transcript yet"); return }
        renameDraft = s.displayLabel
        renaming = s
    }

    func commitRename() async {
        guard let s = renaming, !renameBusy else { return }
        let title = renameDraft
        renameBusy = true
        defer { renameBusy = false }
        if await run("rename", { try $0.rename(s.id, title) }) != nil {
            renaming = nil
            say("renamed")
        }
    }

    func setTags(_ id: String, _ tags: [String]) async {
        if await run("tags", { try $0.setTags(id, tags) }) != nil { say("tags saved") }
    }

    func open(_ ids: [String], fork: Bool, tab: Bool = false) async {
        guard let r = await run("open", refetch: false, { try $0.open(ids, tab: tab, fork: fork) }) else { return }
        if let e = r.error { say(e) } else if r.skipped > 0 { say("opened \(r.opened), skipped \(r.skipped) (directory gone or no transcript)") } else {
            say("opened \(r.opened) in your terminal")
        }
    }

    /// A running session is switched to, not opened a second time. When its Ghostty or Rex tab cannot be found,
    /// the first click says so and a second click within a few seconds resumes it anyway.
    private var focusMissed: String?

    /// Resume from the list or a menu: one running session is switched to, anything else is opened.
    func resume(_ ids: [String]) async {
        if ids.count == 1, let s = rows.first(where: { $0.id == ids[0] }) { await resumeOrFocus(s) } else { await open(ids, fork: false) }
    }

    /// Opens the merge sheet for exactly two selected sessions. The original leads when one is a fork of the other.
    func startMerge() {
        let two = selected
        guard two.count == 2 else { say("Select exactly two sessions to merge"); return }
        mergeLead = (two.first(where: { !$0.fork }) ?? two.max(by: { $0.prompts < $1.prompts })!).id
        mergeGuidance = ""; mergeReply = nil; mergeError = ""
        merging = MergePair(a: two[0], b: two[1])
    }

    func runMerge() async {
        guard let m = merging, !mergeBusy else { return }
        let lead = mergeLead, other = lead == m.a.id ? m.b.id : m.a.id, g = mergeGuidance
        mergeBusy = true; mergeError = ""; mergeReply = nil
        defer { mergeBusy = false }
        let api = self.api
        do { mergeReply = try await Task.detached { try api.merge(lead: lead, other: other, guidance: g) }.value }
        catch { mergeError = error.localizedDescription }
    }

    func openMerge() async {
        guard let r = mergeReply else { return }
        let lead = mergeLead
        let api = self.api
        do {
            try await Task.detached { try api.mergeOpen(lead: lead, file: r.file) }.value
            merging = nil
            say("opened the merged session")
        } catch { mergeError = error.localizedDescription }
    }

    func resumeOrFocus(_ s: Session) async {
        guard s.live != nil, focusMissed != s.id else {
            focusMissed = nil
            await open([s.id], fork: false)
            return
        }
        guard let r = await run("switch", refetch: false, { try $0.focus(s.id) }) else { return }
        if r.focused, r.editor == true {
            // an IDE agent session has no terminal: raise the IDE, and offer to resume it in the terminal
            let host = r.host ?? "an editor"
            say("running in \(host): raised it. Click again to resume it in your terminal instead")
            expireFocusMiss(s.id)
            return
        }
        if r.focused {
            let host = r.host ?? "its window"
            say(r.exact == true ? "switched to its \(host) window" : "raised \(host) (it cannot pick the terminal tab)")
            return
        }
        expireFocusMiss(s.id)
        let where_ = (r.host?.isEmpty == false) ? "no \(r.host!) window found for it" : "could not find the window it runs in"
        say((r.error ?? where_) + ". Click again to resume it here anyway")
    }

    /// Arms "click again to resume it here" for a few seconds.
    private func expireFocusMiss(_ id: String) {
        focusMissed = id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.focusMissed == id { self?.focusMissed = nil }
        }
    }

    /// Selects the session in the running ccs TUI and raises it, or opens a new TUI on it.
    func openInTUI(_ s: Session) async {
        guard let r = await run("tui", refetch: false, { try $0.showInTUI(s.id) }) else { return }
        if r.action == "opened" { say("opened the TUI on this session"); return }
        let host = r.host ?? "its window"
        say(r.exact == true ? "switched to the TUI in \(host)" : "raised \(host) (it cannot pick the TUI's tab)")
    }

    func delete(_ ids: [String]) async {
        guard let r = await run("delete", { try $0.delete(ids) }) else { return }
        say(r.error ?? "moved \(r.moved) to Trash" + (r.skipped > 0 ? " (skipped \(r.skipped) running)" : "") + ". Undo is in the toolbar")
    }

    func undo() async {
        guard let r = await run("undo", { try $0.undo() }) else { return }
        say(r.error ?? "restored \(r.restored)")
    }

    func autoTag(_ ids: [String]) async {
        let ids = Array(ids.prefix(20))
        for id in ids { busy.insert(id) }
        defer { for id in ids { busy.remove(id) } }
        if await run("auto-tag", { try $0.autoTag(ids) }) != nil { say("tagged \(ids.count) session(s)") }
    }

    func loadFacts(_ id: String) async {
        let k = "facts:" + id
        if facts[id] == nil { loading.insert(k) }
        defer { loading.remove(k) }
        if let f = await run("facts", refetch: false, { try $0.facts(id) }) { facts[id] = f }
    }

    /// Branch, dirty count and PR state. Shells out in ccsd, so it is fetched once a minute at most per session.
    func loadRepo(_ id: String) async {
        if let t = repoAt[id], Date().timeIntervalSince(t) < 40, repos[id] != nil { return }
        repoAt[id] = Date()
        let k = "repo:" + id
        if repos[id] == nil { loading.insert(k) }
        defer { loading.remove(k) }
        if let r = await run("repo", refetch: false, { try $0.repo(id) }) { repos[id] = r } else { repoAt[id] = nil }
    }

    /// True while some PR of the session can still change: open, or not read yet. Merged and closed PRs are final.
    func prsLive(_ id: String) -> Bool {
        guard let list = prs[id] else { return true }
        return list.contains { $0.pr == nil || $0.pr?.state == "OPEN" }
    }

    func loadPRs(_ id: String) async {
        if let t = prsAt[id], Date().timeIntervalSince(t) < 40, prs[id] != nil { return }
        prsAt[id] = Date()
        let k = "prs:" + id
        if prs[id] == nil { loading.insert(k) }
        defer { loading.remove(k) }
        if let r = await run("pull requests", refetch: false, { try $0.prs(id) }) { prs[id] = r } else { prsAt[id] = nil }
    }

    func loadTimeline(_ id: String) async {
        let k = "timeline:" + id
        if timelines[id] == nil { loading.insert(k) }
        defer { loading.remove(k) }
        if let t = await run("history", refetch: false, { try $0.timeline(id) }) { timelines[id] = t }
    }

    /// Asks one question about a session. One model call, so it only runs on an explicit send.
    func askSession(_ id: String, _ text: String) async {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !qBusy.contains(id) else { return }
        qBusy.insert(id)
        qDraft[id] = ""
        defer { qBusy.remove(id) }
        let api = self.api
        var list = qa[id] ?? []
        do {
            let a = try await Task.detached { try api.askSession(id, q) }.value
            list.append(QA(question: q, answer: a))
        } catch {
            list.append(QA(question: q, answer: error.localizedDescription, failed: true))
        }
        qa[id] = list
    }

    func clearQA(_ id: String) { qa[id] = nil }

    func loadResume(_ id: String) async {
        if let r = await run("detail", refetch: false, { try $0.session(id) }), let cmd = r.resume { resumes[id] = cmd }
    }

    /// Shows the newest cached brief for this session, stale or not. Never calls the model.
    func showCachedBrief(_ id: String) async {
        guard briefID != id, !briefBusy else { return }
        if let r = await run("brief", refetch: false, { try $0.brief(id, force: false, cachedOnly: true) }), r.data != nil || !r.brief.isEmpty {
            apply(r, id)
        }
    }

    /// Visiting a session shows its cached brief at once. With none, one is generated after a short
    /// pause, so clicking past sessions costs nothing. A stale brief is never regenerated on its own.
    func ensureBrief(_ id: String, canMake: Bool) async {
        await showCachedBrief(id)
        guard canMake, briefID != id else { return }
        try? await Task.sleep(for: .milliseconds(700))
        if Task.isCancelled || selection != [id] || briefID == id { return }
        await loadBrief(id)
    }

    private func apply(_ r: API.BriefReply, _ id: String) {
        briefID = id
        briefText = r.brief
        briefData = r.data
        briefStale = r.stale ?? false
        briefAt = Date(timeIntervalSince1970: r.at ?? 0)
    }

    /// Another process (the TUI) wrote a brief: show it for the selected session without a spinner or a model call.
    func refreshBrief() async {
        guard let id = briefID, !briefBusy else { return }
        if let r = await run("brief", refetch: false, { try $0.brief(id, force: false, cachedOnly: true) }), briefID == id, !r.brief.isEmpty {
            apply(r, id)
        }
    }

    func loadBrief(_ id: String, force: Bool = false) async {
        briefID = id
        briefBusy = true
        briefText = ""
        briefData = nil
        briefStale = false
        defer { briefBusy = false }
        if let r = await run("brief", refetch: false, { try $0.brief(id, force: force) }), briefID == id {
            apply(r, id)
        } else if briefID == id {
            briefID = nil
        }
    }

    func ask(_ text: String, deep: Bool) async {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        defer { searching = false }
        guard let h = await run(deep ? "deep search" : "ask", refetch: false, { deep ? try $0.deep(q) : try $0.ask(q) }) else { return }
        if h.isEmpty { say("no matching session found"); return }
        hits = h
        hitKind = deep ? "deep" : "ask"
        hitQuery = q
        selection = []
        await refresh()
        say("\(h.count) matches")
    }

    func clearHits() {
        guard hits != nil else { return }
        hits = nil
        refreshSoon()
    }

    func selectAllRows() { selection = Set(rows.map(\.id)) }

    /// What the delete confirmation shows: every title for a small batch, else the 5 oldest and 5 newest.
    var deletePreview: String {
        let ss = fetched.filter { selection.contains($0.id) }.sorted { $0.mtime < $1.mtime }
        func line(_ s: Session) -> String { "• \(String(s.displayLabel.prefix(60))) (\(s.prompts) prompts)" }
        if ss.count <= 10 { return ss.map(line).joined(separator: "\n") }
        return "Oldest:\n" + ss.prefix(5).map(line).joined(separator: "\n") + "\n\nNewest:\n" + ss.suffix(5).map(line).joined(separator: "\n")
    }

    func clearFilters() {
        query = ""; tagFilter = ""
        staleOnly = false; preOnly = false; liveOnly = false; waitOnly = false; forksOnly = false
        clearHits()
    }

    var filtersActive: Bool { !tagFilter.isEmpty || staleOnly || preOnly || liveOnly || waitOnly || forksOnly }
}
