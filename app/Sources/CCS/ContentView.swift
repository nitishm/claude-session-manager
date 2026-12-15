import SwiftUI

struct ContentView: View {
    @Bindable var store: Store
    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 420, ideal: 520)
        } detail: {
            detail
        }
        .searchable(text: $store.query, placement: .toolbar, prompt: "Search title, dir, tags, prompts")
        .toolbar { toolbar }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar(removing: .title)
        .safeAreaInset(edge: .bottom) { statusBar }
        .sheet(isPresented: $store.editingTags) {
            if let s = store.single { TagEditor(store: store, session: s) }
        }
        .sheet(item: $store.asking) { mode in AskSheet(store: store, mode: mode) }
        .sheet(item: $store.merging) { pair in MergeSheet(store: store, pair: pair) }
        .sheet(item: $store.renaming) { s in RenameSheet(store: store, session: s) }
        .confirmationDialog("Move \(store.selection.count) session(s) to the Trash?", isPresented: $store.confirmDelete) {
            Button("Move to Trash", role: .destructive) {
                let ids = Array(store.selection)
                Task { await store.delete(ids) }
            }
        } message: { Text("\(store.deletePreview)\n\nRunning sessions are skipped. Undo in the toolbar restores the last batch.") }
        .confirmationDialog("Stop this running session?", isPresented: Binding(get: { store.stopping != nil }, set: { if !$0 { store.stopping = nil } }), presenting: store.stopping) { s in
            Button("Stop", role: .destructive) { Task { await store.stop(s, force: false) } }
            Button("Force stop (kill)", role: .destructive) { Task { await store.stop(s, force: true) } }
        } message: { s in
            let host = (s.live?.host?.isEmpty == false) ? " It runs in \(s.live!.host!)." : ""
            Text("\(s.displayLabel)\(host)\n\nStop ends the process, like closing it. Anything unsaved in the session is lost. Force stop kills it at once, for a session that ignores Stop.")
        }
        .frame(minWidth: 900, minHeight: 520)
    }

    // MARK: sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarHeader
            Divider()
            if store.hits != nil {
                HStack {
                    Image(systemName: store.hitKind == "deep" ? "doc.text.magnifyingglass" : "sparkles")
                    Text("\(store.hitKind == "deep" ? "Deep search" : "Ask"): \(store.hitQuery)").lineLimit(1)
                    Spacer()
                    Button("Clear") { store.clearHits() }.buttonStyle(.link).clickable("clearhits")
                }
                .font(.callout).padding(.horizontal, 12).padding(.vertical, 6).background(.quaternary)
            }
            if store.mode == .sessions, store.staleOnly { shortBanner }
            if case .down(let why) = store.conn { downBanner(why) }
            if store.mode == .artifacts {
                ArtifactList(store: store)
            } else {
            List(selection: $store.selection) {
                ForEach(store.rows) { s in
                    SessionRow(session: s, busy: store.busy.contains(s.id), why: store.why(s.id), selected: store.selection.contains(s.id))
                        .tag(s.id)
                        .contextMenu { rowMenu(s) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .overlay { if store.rows.isEmpty, store.conn == .ok { empty } }
            .onKeyPress(.return) {
                guard !store.selection.isEmpty else { return .ignored }
                Task { await store.resume(Array(store.selection)) }
                return .handled
            }
            }
        }
        .background(Theme.sidebarBG)
    }

    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(store.mode.rawValue).font(Theme.heading(26))
                Text("\(store.mode == .artifacts ? store.artifactShown.count : store.rows.count)").font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 1).background(Color.primary.opacity(0.08), in: Capsule())
                Spacer(minLength: 4)
                if store.mode == .sessions {
                Menu {
                    Picker("Sort", selection: $store.sort) { ForEach(Store.sorts, id: \.self) { Text($0.capitalized).tag($0) } }
                    Toggle("Reverse", isOn: $store.reverse)
                } label: { Label(store.sort.capitalized + (store.reverse ? " ↑" : ""), systemImage: "arrow.up.arrow.down").font(.caption) }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
            HStack(spacing: 8) {
                ModeSwitch(store: store)
            }
            // Both modes keep a third row, so the title and switch stay put when you toggle.
            if store.mode == .artifacts {
            HStack(spacing: 6) {
                filterChip("Search inside pages", nil, $store.artDeep, .orange, "chip:artdeep")
                Spacer(minLength: 0)
            }
            } else {
            HStack(spacing: 6) {
                filterChip("Running", store.live.count, $store.liveOnly, .green, "chip:live")
                filterChip("Needs you", store.waitCount, $store.waitOnly, .blue, "chip:wait")
                filterChip("Short ≤\(store.shortPreset.max)", nil, $store.staleOnly, .orange, "chip:stale")
                filterChip("Forks", nil, $store.forksOnly, .purple, "chip:forks")
                Spacer(minLength: 0)
            }
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: Theme.headerHeight, maxHeight: Theme.headerHeight, alignment: .leading)
        .background(Theme.headerBG)
    }

    private func shortLabel(_ i: Int) -> String {
        let p = Store.shortPresets[i]
        return "≤\(p.max) prompts, \(p.days == 0 ? "any age" : "older than \(p.days) days")"
    }

    /// Shown while the Short filter is on: how many match, how loose the filter is, and the mass actions.
    private var shortBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(.orange)
            Text("\(store.rows.count) short").font(.callout.weight(.semibold))
            Menu {
                Picker("Short means", selection: $store.shortLevel) {
                    ForEach(Store.shortPresets.indices, id: \.self) { Text(shortLabel($0)).tag($0) }
                }
            } label: { Text(shortLabel(store.shortLevel)).font(.caption) }
                .menuStyle(.borderlessButton).fixedSize()
            Spacer()
            Button("Select all") { store.selectAllRows() }.disabled(store.rows.isEmpty).clickable("short:all", enabled: !store.rows.isEmpty)
            Button("Move to Trash…", role: .destructive) { store.selectAllRows(); store.confirmDelete = true }
                .disabled(store.rows.isEmpty).clickable("short:trash", enabled: !store.rows.isEmpty)
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(Color.orange.opacity(0.14))
    }

    private func filterChip(_ title: String, _ n: Int?, _ on: Binding<Bool>, _ color: Color, _ key: String) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            HStack(spacing: 4) {
                Text(title)
                if let n, n > 0 { Text("\(n)").monospacedDigit() }
            }
            .font(.caption.weight(.semibold)).foregroundStyle(on.wrappedValue ? Color.white : color.mix(with: .primary, by: 0.35))
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(on.wrappedValue ? color : color.opacity(store.hover == key ? 0.34 : 0.22), in: Capsule())
        }
        .buttonStyle(.plain).onHover { store.setHover(key, $0) }.clickable()
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No sessions", systemImage: "tray")
        } description: {
            Text(store.query.isEmpty && !store.filtersActive ? "Nothing found in ~/.claude/projects." : "Nothing matches this search and these filters.")
        } actions: {
            if !store.query.isEmpty || store.filtersActive { Button("Clear filters") { store.clearFilters() }.clickable("clearf") }
        }
    }

    private func downBanner(_ why: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(why).font(.callout).textSelection(.enabled)
            Spacer()
        }
        .padding(10).background(.orange.opacity(0.12))
    }

    @ViewBuilder private func rowMenu(_ s: Session) -> some View {
        let ids = store.selection.contains(s.id) ? Array(store.selection) : [s.id]
        Button("Resume") { Task { await store.resume(ids) } }
        Button("Fork") { Task { await store.open(ids, fork: true) } }
        if ids.count == 1 { Button("Rename…") { store.startRename(s) } }
        if ids.count == 2 { Button("Merge these two…") { store.selection = Set(ids); store.startMerge() } }
        Divider()
        Button(s.pinned ? "Unpin" : "Pin") { Task { await store.pin(ids) } }
        Button("Auto-tag with Claude") { Task { await store.autoTag(ids) } }
        Divider()
        Button("Move to Trash…", role: .destructive) { store.selection = Set(ids); store.confirmDelete = true }
    }

    // MARK: detail

    private var detail: some View {
        Group {
            if store.single != nil {
                detailBody
            } else {
                VStack(spacing: 0) {
                    Color.clear.frame(height: Theme.headerHeight).background(Theme.headerBG, ignoresSafeAreaEdges: .top)
                    Divider()
                    detailBody.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(Theme.detailBG, ignoresSafeAreaEdges: .all)
    }

    @ViewBuilder private var detailBody: some View {
        if store.mode == .artifacts {
            ArtifactDetail(store: store)
        } else if let s = store.single {
            DetailView(store: store, session: s)
        } else if store.selection.count > 1 {
            ContentUnavailableView("\(store.selection.count) sessions selected", systemImage: "checklist",
                                   description: Text(store.selection.count == 2 ? "Return resumes them both. Merge combines them into one new session." : "Return resumes them all. Right-click for more."))
        } else {
            ContentUnavailableView("Select a session", systemImage: "text.bubble",
                                   description: Text("Search above, or ask Claude to find one."))
        }
    }

    // MARK: toolbar and status

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if store.mode == .artifacts { artifactToolbar } else { sessionToolbar }
    }

    @ToolbarContentBuilder private var artifactToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Menu {
                Picker("Sort", selection: $store.artSort) {
                    ForEach(Store.artSorts, id: \.self) { Text($0.capitalized).tag($0) }
                }
                Toggle("Reverse", isOn: $store.artReverse)
            } label: { Label("Sort: \(store.artSort)\(store.artReverse ? " ↑" : "")", systemImage: "arrow.up.arrow.down") }

            Menu {
                Picker("Kind", selection: $store.artKind) {
                    Text("All pages").tag("all")
                    Text("Local pages").tag("local")
                    Text("Web only (claude.ai)").tag("web")
                }
                Picker("Folder", selection: $store.artDir) {
                    Text("Any folder").tag("")
                    ForEach(store.artDirs, id: \.self) { Text($0).tag($0) }
                }
                Divider()
                Button("Clear filters") { store.clearArtFilters() }
            } label: {
                Label("Filter", systemImage: store.artFiltersActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
        }
        ToolbarItemGroup {
            Button { if let a = store.artifact, let u = URL(string: a.url) { NSWorkspace.shared.open(u) } } label: { Label("Open", systemImage: "arrow.up.right.square") }
                .disabled(store.artifact == nil).help("Open the page in the browser")
            Button { if let a = store.artifact { store.copy(a.url, note: "copied the artifact link") } } label: { Label("Copy link", systemImage: "link") }
                .disabled(store.artifact == nil).help("Copy the page link")
            Button { if let a = store.artifact { store.goToSession(a.sessionId) } } label: { Label("Go to session", systemImage: "text.bubble") }
                .disabled(store.artifact == nil).help("Jump to the session that made it")
        }
    }

    @ToolbarContentBuilder private var sessionToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Menu {
                Picker("Sort", selection: $store.sort) {
                    ForEach(Store.sorts, id: \.self) { Text($0.capitalized).tag($0) }
                }
                Toggle("Reverse", isOn: $store.reverse)
            } label: { Label("Sort: \(store.sort)\(store.reverse ? " ↑" : "")", systemImage: "arrow.up.arrow.down") }

            Menu {
                Toggle("Running", isOn: $store.liveOnly)
                Toggle("Needs you", isOn: $store.waitOnly)
                Toggle("Before last reboot", isOn: $store.preOnly)
                Toggle("Forks", isOn: $store.forksOnly)
                Toggle("Short sessions", isOn: $store.staleOnly)
                Picker("Short means", selection: $store.shortLevel) {
                    ForEach(Store.shortPresets.indices, id: \.self) { Text(shortLabel($0)).tag($0) }
                }
                if !store.tagCounts.isEmpty {
                    Divider()
                    Picker("Tag", selection: $store.tagFilter) {
                        Text("Any tag").tag("")
                        ForEach(store.tagCounts, id: \.name) { Text("#\($0.name) (\($0.n))").tag($0.name) }
                    }
                }
                Divider()
                Button("Clear filters") { store.clearFilters() }
            } label: {
                Label("Filter", systemImage: store.filtersActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }

            Button { store.asking = .ask } label: { Label("Ask Claude", systemImage: "sparkles") }
                .keyboardShortcut("k", modifiers: .command).help("Find a session by describing it (⌘K)")
            Button { store.asking = .deep } label: { Label("Deep search", systemImage: "doc.text.magnifyingglass") }
                .keyboardShortcut("f", modifiers: [.command, .shift]).help("Search inside every transcript (⇧⌘F)")
        }
        ToolbarItemGroup {
            Button { Task { await store.pin(Array(store.selection)) } } label: { Label("Pin", systemImage: "star") }
                .keyboardShortcut("p", modifiers: .command).disabled(store.selection.isEmpty).help("Pin or unpin (⌘P)")
            Button { store.startMerge() } label: { Label("Merge", systemImage: "arrow.triangle.merge") }
                .disabled(store.selection.count != 2).help("Merge the two selected sessions into a new one")
            Button { store.confirmDelete = true } label: { Label("Trash", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: .command).disabled(store.selection.isEmpty).help("Move to Trash (⌘⌫)")
            Button { Task { await store.undo() } } label: { Label("Undo delete", systemImage: "arrow.uturn.backward") }
                .help("Restore the last deleted batch")
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            switch store.conn {
            case .starting: ProgressView().controlSize(.small); Text("starting ccsd…")
            case .ok: Text("\(store.rows.count) sessions · \(store.live.count) running\(store.busyCount > 0 ? " · \(store.busyCount) working" : "")")
            case .down: Text("disconnected").foregroundStyle(.orange)
            }
            Spacer()
            if !store.flash.isEmpty { Text(store.flash).lineLimit(1).transition(.opacity) }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
        .animation(.default, value: store.flash)
    }
}

struct AskSheet: View {
    @Bindable var store: Store
    let mode: Store.AskMode

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mode.title).font(.headline)
            TextField(mode.hint, text: $store.askDraft).textFieldStyle(.roundedBorder).onSubmit(go)
            if mode == .ask {
                Text("Sends a compact index of your sessions to Claude (Haiku). Takes 5-15 seconds.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Reads every transcript on disk. Every word must appear.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if store.searching { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { store.asking = nil }.keyboardShortcut(.cancelAction)
                Button("Search", action: go).keyboardShortcut(.defaultAction).disabled(store.askDraft.trimmingCharacters(in: .whitespaces).isEmpty || store.searching)
            }
        }
        .padding(18).frame(width: 460)
    }

    private func go() {
        let q = store.askDraft
        let deep = mode == .deep
        Task {
            await store.ask(q, deep: deep)
            store.asking = nil
        }
    }
}
