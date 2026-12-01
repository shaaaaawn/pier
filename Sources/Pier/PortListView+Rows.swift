import AppKit
import SwiftUI

// Split out of PortListView.swift, which had grown to ~1,370 lines — a fifth of
// the app. Extensions of the same type rather than new View structs: the pieces
// share a lot of @State (the expanded row, the hovered row, the pending
// confirmation), and threading all of that through as bindings would trade one
// kind of complexity for a worse one.
//
// Swift only lets extensions see `private` members within the same file, so
// members crossed by this split are module-internal now. They stay unavailable
// outside the Pier module, which is the boundary that actually matters here.

// Port rows: clusters, single rows, expansion, and every row sub-piece.
extension PortListView {
  // MARK: - Rows

  func rowView(
    _ row: PortRow, groupTitle: String, watchedPorts: Set<Int>, lanIP: String?
  ) -> some View {
    VStack(spacing: 0) {
      if row.isCluster {
        clusterRow(row, groupTitle: groupTitle, watchedPorts: watchedPorts, lanIP: lanIP)
        if isClusterExpanded(row) {
          ForEach(row.entries) { entry in
            subRow(entry, watchedPorts: watchedPorts, lanIP: lanIP)
            expansion(for: entry)
          }
        }
      } else {
        singleRow(row.primary, groupTitle: groupTitle, watchedPorts: watchedPorts, lanIP: lanIP)
        expansion(for: row.primary)
      }
    }
  }

  func isClusterExpanded(_ row: PortRow) -> Bool {
    row.autoExpanded || expandedClusters.contains(row.id)
  }

  func toggleCluster(_ row: PortRow) {
    if expandedClusters.contains(row.id) {
      expandedClusters.remove(row.id)
    } else {
      expandedClusters.insert(row.id)
    }
  }

  func singleRow(
    _ entry: PortEntry, groupTitle: String, watchedPorts: Set<Int>, lanIP: String?
  ) -> some View {
    // The group header already names the attribution; only show a badge when
    // it adds something (a cmux surface), and promote the process line when it
    // doesn't — one tighter line instead of two saying the same thing.
    HoverableRow(loadTooltip: { done in loadTooltip(entry, completion: done) }) {
      isHovered, tooltip in
      HStack(alignment: .center, spacing: 10) {
        portButton(entry)
        VStack(alignment: .leading, spacing: 2) {
          titleLine(entry, groupTitle: groupTitle, watchedPorts: watchedPorts, lanIP: lanIP)
          metaLine(entry, groupTitle: groupTitle)
        }
        Spacer(minLength: 4)
        trailingSlot(entry, isHovered: isHovered)
      }
      .padding(.leading, 12)
      .padding(.trailing, 10)
      .padding(.vertical, 4.5)
      .background(rowHighlight(isHovered))
      .contentShape(Rectangle())
      .onTapGesture { togglePreview(entry) }
      .help(tooltip)
      .contextMenu { portContextMenu(entry, watchedPorts: watchedPorts, lanIP: lanIP) }
    }
  }

  /// Anywhere on a row toggles its preview. UDP (and anything without a
  /// browsable URL) has nothing to show, so it stays inert rather than
  /// opening an empty card. The port button and trailing actions are child
  /// buttons and keep their own taps.
  func togglePreview(_ entry: PortEntry) {
    guard entry.previewURL != nil else { return }
    toggle(entry.id, mode: .preview)
  }

  /// One row is expanded at a time; clicking the same mode again collapses it,
  /// clicking the other mode switches without a collapse in between.
  func toggle(_ id: String, mode: RowExpansion.Mode) {
    if expanded?.id == id, expanded?.mode == mode {
      expanded = nil
    } else {
      expanded = RowExpansion(id: id, mode: mode)
    }
  }

  /// The drawer under a row: web preview or log tail.
  @ViewBuilder
  func expansion(for entry: PortEntry) -> some View {
    if expanded?.id == entry.id {
      switch expanded?.mode {
      case .logs:
        LogPanelView(
          source: LogSource.resolve(port: entry),
          toolPath: monitor.toolPath(for: LogSource.resolve(port: entry)),
          cmuxPassword: monitor.cmuxPassword,
          fixtureLines: monitor.isFixture ? FixtureData.logLines : nil,
          active: monitor.windowVisible || monitor.isFixture)
      default:
        PortPreviewView(
          entry: entry,
          fixtureState: monitor.isFixture ? (PreviewIdleState.forcedState ?? .loaded) : nil,
          cardWidth: previewCardWidth,
          panelVisible: PreviewIdleState.forcedPanelVisible ?? monitor.windowVisible)
      }
    }
  }

  func clusterRow(
    _ row: PortRow, groupTitle: String, watchedPorts: Set<Int>, lanIP: String?
  ) -> some View {
    let entry = row.primary
    return HoverableRow { isHovered, _ in
      HStack(alignment: .center, spacing: 10) {
        portButton(entry)
        VStack(alignment: .leading, spacing: 2) {
          titleLine(
            entry, groupTitle: groupTitle, count: row.totalCount,
            watchedPorts: watchedPorts, lanIP: lanIP)
          metaLine(entry, groupTitle: groupTitle)
        }
        Spacer(minLength: 4)
        // A cluster is one pid holding several ports, so it gets its own kill —
        // otherwise the only way to stop it was to expand the cluster first and
        // kill a child row, which reads as "kill does nothing".
        ZStack(alignment: .trailing) {
          usageStrip(entry.usage, pid: entry.pid)
            .opacity(isHovered ? 0 : 1)
          clusterKillButton(entry, visible: isHovered)
        }
      }
      .padding(.leading, 12)
      .padding(.trailing, 10)
      .padding(.vertical, 4.5)
      .background(rowHighlight(isHovered))
      .overlay(alignment: .leading) {
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .bold))
          .foregroundStyle(.secondary)
          .rotationEffect(.degrees(isClusterExpanded(row) ? 90 : 0))
          .padding(.leading, 4)
      }
      .contentShape(Rectangle())
      .onTapGesture { toggleCluster(row) }
      .contextMenu { portContextMenu(row.primary, watchedPorts: watchedPorts, lanIP: lanIP) }
    }
  }

  func subRow(_ entry: PortEntry, watchedPorts: Set<Int>, lanIP: String?) -> some View {
    HoverableRow(loadTooltip: { done in loadTooltip(entry, completion: done) }) {
      isHovered, tooltip in
      HStack(alignment: .center, spacing: 8) {
        portButton(entry)
        Text(entry.bindSummary)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 4)
        trailingSlot(entry, isHovered: isHovered)
      }
      .padding(.leading, 26)
      .padding(.trailing, 10)
      .padding(.vertical, 3)
      .background(rowHighlight(isHovered))
      .contentShape(Rectangle())
      .onTapGesture { togglePreview(entry) }
      .help(tooltip)
      .contextMenu { portContextMenu(entry, watchedPorts: watchedPorts, lanIP: lanIP) }
    }
  }

  // MARK: - Row pieces

  /// Monospaced, right-aligned port in a fixed-width column; click copies
  /// `localhost:<port>` with brief checkmark feedback.
  func portButton(_ entry: PortEntry) -> some View {
    Button {
      copyAddress(entry)
    } label: {
      Group {
        if copiedID == entry.id {
          Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.green)
        } else {
          Text(verbatim: "\(entry.port)")
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(.primary)
        }
      }
      .frame(width: 54, alignment: .trailing)
    }
    .buttonStyle(.plain)
    .help("Copy localhost:\(entry.port)")
  }

  func isShowing(_ id: String, _ mode: RowExpansion.Mode) -> Bool {
    expanded?.id == id && expanded?.mode == mode
  }

  /// Right-click: copy, open, hide. Hiding is the lightweight answer to "this
  /// port is always there and I don't care" — it keeps running, unlisted.
  @ViewBuilder
  func portContextMenu(_ entry: PortEntry, watchedPorts: Set<Int>, lanIP: String?) -> some View {
    if let url = entry.previewURL {
      Button("Open in Browser") { NSWorkspace.shared.open(url) }
    }
    Button("Copy localhost:\(String(entry.port))") { copyAddress(entry) }
    if entry.isOnLAN, let ip = lanIP {
      Button("Copy LAN URL (\(ip):\(String(entry.port)))") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("http://\(ip):\(entry.port)", forType: .string)
      }
    }
    if let tunnel = entry.tunnel ?? entry.tunnelEndpoint?.link, let url = tunnel.publicURL {
      Divider()
      if let browsable = tunnel.browsableURL {
        Button("Open Public URL (\(url.host ?? browsable.absoluteString))") {
          NSWorkspace.shared.open(browsable)
        }
      }
      Button("Copy Public URL") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
      }
    }
    Divider()
    if watchedPorts.contains(entry.port) {
      Button("Stop Notifying for :\(String(entry.port))") { WatchedPorts.toggle(entry.port) }
    } else {
      Button("Notify When :\(String(entry.port)) Starts or Stops") {
        WatchedPorts.toggle(entry.port)
        // The first watch is the moment to ask — it's what the prompt is for.
        Notifier.shared.requestPermission()
      }
    }
    Button("Hide :\(String(entry.port))") {
      HiddenPorts.hide(entry.port)
      monitor.refresh()
    }
    Button("Hidden Ports…") {
      NotificationCenter.default.post(name: .pierOpenSettings, object: nil)
    }
  }

  /// Kill for a clustered row — one pid, so it takes every port under it.
  func clusterKillButton(_ entry: PortEntry, visible: Bool) -> some View {
    Button {
      pending = .kill(entry)
    } label: {
      Image(systemName: "xmark.circle")
        .foregroundStyle(visible ? Color.red : Color.secondary)
    }
    .buttonStyle(.borderless)
    .font(.system(size: 12))
    .opacity(visible ? 1 : 0)
    .allowsHitTesting(visible)
    .help("Kill pid \(entry.pid) (all its ports)")
  }

  /// Log-tail toggle. Always shown so the affordance is discoverable, dimmed
  /// when the row has no readable source — clicking still explains why rather
  /// than doing nothing.
  func logsButton(_ id: String, source: LogSource) -> some View {
    Button {
      toggle(id, mode: .logs)
    } label: {
      Image(systemName: isShowing(id, .logs) ? "text.alignleft" : "text.alignleft")
        .opacity(source.isAvailable ? 1 : 0.4)
    }
    .foregroundStyle(isShowing(id, .logs) ? Color.accentColor : .secondary)
    .help(source.isAvailable ? "Tail \(source.label)" : source.label)
  }

  /// CPU sparkline + percentage for a row, shown where the action buttons live
  /// and swapped out for them on hover — usage at a glance while scanning, and
  /// the controls only when you're aiming at them.
  @ViewBuilder
  func usageStrip(_ usage: Usage?, pid: Int32) -> some View {
    if let usage {
      HStack(spacing: 5) {
        SparklineView(
          heights: Sparkline.heights(monitor.history.series(for: pid)),
          tint: usageTint(usage.cpu))
        Text(usage.cpuLabel)
          .font(.system(size: 10, weight: .medium, design: .monospaced))
          .foregroundStyle(.secondary)
          .frame(width: 30, alignment: .trailing)
      }
      .help("CPU \(usage.cpuLabel) · memory \(usage.memoryLabel)")
    }
  }

  /// Quiet until it isn't: gray idle, accent when busy, orange when hot.
  func usageTint(_ cpu: Double) -> Color {
    if cpu >= 80 { return .orange }
    if cpu >= 15 { return .accentColor }
    return Color(nsColor: .tertiaryLabelColor)
  }

  /// "×N" pill for a clustered row's hidden children.
  func countChip(_ count: Int) -> some View {
    Text(verbatim: "×\(count)")
      .font(.system(size: 9, weight: .medium, design: .rounded))
      .padding(.horizontal, 5)
      .padding(.vertical, 1)
      .background(Color.secondary.opacity(0.15), in: Capsule())
      .foregroundStyle(.secondary)
  }

  // MARK: - Two-line rows
  //
  // Line one says what it is; line two, quietly, everything else. The old
  // layout led with a coloured attribution pill on every row — "Claude Code"
  // twelve times down a list — and filled the second line with pids and bind
  // addresses. Attribution is now the agent's own icon in secondary text,
  // shown only where the section header doesn't already say it; addresses
  // moved to the tooltip, replaced by the two facts that matter: how long it's
  // been up, and whether the network can reach it.

  /// Name, then tags that only appear when they mean something.
  func titleLine(
    _ entry: PortEntry, groupTitle: String, count: Int? = nil,
    watchedPorts: Set<Int>, lanIP: String?
  ) -> some View {
    // No leading glyph: names line up down the list, and a dev server already
    // reads as one — "Vite", "Angular · storefront".
    HStack(spacing: 5) {
      Text(verbatim: Self.rowName(entry, groupTitle: groupTitle))
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.tail)
        .layoutPriority(1)
      if let count, count > 1 { countChip(count) }
      if entry.isOnLAN {
        tag("LAN", tint: Color(nsColor: .systemBlue))
          .help(lanHelp(entry, ip: lanIP))
      }
      if let tunnel = entry.tunnel {
        // LAN is your network; public is the internet.
        tag("public", tint: Color(nsColor: .systemPurple))
          .help(tunnel.help)
      }
      if let dead = entry.tunnelEndpoint?.deadTargets, let first = dead.first {
        tag("no server", tint: Self.detachedTint)
          .help(
            "Nothing is listening on :\(first), so anyone opening "
              + "\(entry.tunnelEndpoint?.link.publicURL?.absoluteString ?? "the tunnel") "
              + "gets an error page.")
      }
      if entry.detached {
        tag("detached", tint: Self.detachedTint)
          .help(
            "Whatever started this — an agent, a terminal — has exited. It's still serving.")
      }
      if watchedPorts.contains(entry.port) {
        Image(systemName: "bell.fill")
          .font(.system(size: 9))
          .foregroundStyle(.secondary)
          .help("Pier notifies you when :\(entry.port) starts or stops")
      }
    }
  }

  /// Agent (when the header doesn't already say it) · age · pid · UDP.
  func metaLine(_ entry: PortEntry, groupTitle: String) -> some View {
    let extra = entry.attribution.rowBadge(inGroup: groupTitle)
    let age = entry.age(now: Date())
    let host = entry.tunnelEndpoint?.link.publicURL?.host
    return HStack(spacing: 4) {
      if let extra {
        badgeIcon(entry.attribution)
        // Who started it outranks the pid when the line runs short.
        Text(extra)
          .lineLimit(1)
          .truncationMode(.tail)
          .layoutPriority(2)
      }
      // A tunnel's public host is the one thing its row is for.
      if let host {
        if extra != nil { separator }
        Text(verbatim: host)
          .lineLimit(1)
          .truncationMode(.middle)
          .layoutPriority(3)
          .help("https://\(host) — right-click to open or copy")
      }
      if let age {
        if extra != nil || host != nil { separator }
        Text(age)
          .help("Running for \(age)")
          .layoutPriority(1)
      }
      // The pid gives way first, and whole — never a stub like "pi".
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 4) {
          if extra != nil || age != nil || host != nil { separator }
          Text(verbatim: "pid \(entry.pid)")
        }
        Color.clear.frame(width: 0, height: 0)
      }
      if entry.proto == .udp {
        separator
        Text("UDP")
      }
    }
    .font(.system(size: 10.5))
    .foregroundStyle(.secondary)
    .lineLimit(1)
    .help(entry.attribution.badgeLabel)
  }

  private var separator: some View {
    Text("·").foregroundStyle(.tertiary)
  }

  func tag(_ text: String, tint: Color) -> some View {
    Text(text)
      .font(.system(size: 9, weight: .semibold))
      .padding(.horizontal, 5)
      .padding(.vertical, 1)
      .background(tint.opacity(0.14), in: Capsule())
      .foregroundStyle(tint)
  }

  /// The same adaptive orange as the strain dot: readable in light and dark.
  static var detachedTint: Color {
    MemoryPressure.warning.statusTint.map { Color(nsColor: $0) } ?? .orange
  }

  func lanHelp(_ entry: PortEntry, ip: String?) -> String {
    var text =
      "Listening on every interface (\(entry.bindSummary)) — other devices on your "
      + "network can reach it unless the firewall blocks it."
    if let ip { text += "\nhttp://\(ip):\(entry.port)" }
    return text
  }

  /// The row's name: a dev server's framework and project, else the process.
  static func rowName(_ entry: PortEntry, groupTitle: String?) -> String {
    guard let dev = entry.dev else { return entry.role ?? entry.processName }
    return dev.project != nil && dev.project == groupTitle ? dev.framework : dev.label
  }

  /// `emphasized` promotes the process name to the row's primary line — used
  /// when the badge was dropped as redundant with the group header.
  ///
  /// A dev server is named for what it is — "Angular · shawns-www" — instead
  /// of its runtime ("node"), which is the same word for half the list. Under
  /// a project header (the Dev scope) the project is dropped as repetition.
  func subline(
    _ entry: PortEntry, emphasized: Bool = false, groupTitle: String? = nil
  ) -> some View {
    HStack(spacing: 5) {
      if entry.dev != nil {
        Image(systemName: "hammer")
          .font(.system(size: 9))
          .foregroundStyle(.secondary)
          .help("Dev server")
      }
      // verbatim: Text() localizes interpolated Ints (grouping separators in pids)
      Text(verbatim: Self.rowName(entry, groupTitle: groupTitle))
        .font(.system(size: emphasized ? 12 : 11, weight: emphasized ? .medium : .regular))
        .foregroundStyle(emphasized ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        // The name is what the row is for; pid and bind address give way first.
        .layoutPriority(1)
      Text(verbatim: "· \(entry.pid)")
      if entry.proto == .udp {
        Text("UDP")
      }
      Text(entry.bindSummary)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .font(.system(size: 11))
    .foregroundStyle(.secondary)
    .lineLimit(1)
  }

  /// Trailing slot: usage while idle, actions on hover. Both occupy the same
  /// space so rows never reflow as the pointer moves.
  func trailingSlot(_ entry: PortEntry, isHovered: Bool) -> some View {
    ZStack(alignment: .trailing) {
      usageStrip(entry.usage, pid: entry.pid)
        .opacity(isHovered ? 0 : 1)
      actionButtons(entry, visible: isHovered)
    }
  }

  /// Hover-revealed actions in a stable-width trailing slot. Kill is the only
  /// red element — and only while its row is hovered.
  func actionButtons(_ entry: PortEntry, visible: Bool) -> some View {
    HStack(spacing: 10) {
      if entry.proto == .tcp {
        Button {
          toggle(entry.id, mode: .preview)
        } label: {
          Image(systemName: isShowing(entry.id, .preview) ? "eye.fill" : "eye")
        }
        .help(isShowing(entry.id, .preview) ? "Hide preview" : "Show preview")
        Button {
          openInBrowser(entry)
        } label: {
          Image(systemName: "globe")
        }
        .help("Open in default browser")
      }
      logsButton(entry.id, source: LogSource.resolve(port: entry))
      Button {
        pending = .kill(entry)
      } label: {
        Image(systemName: "xmark.circle")
          .foregroundStyle(visible ? Color.red : Color.secondary)
      }
      .help("Kill process")
    }
    .font(.system(size: 12))
    .buttonStyle(.borderless)
    .foregroundStyle(.secondary)
    .opacity(visible ? 1 : 0)
    .allowsHitTesting(visible)
    .frame(width: entry.proto == .tcp ? 88 : 44, alignment: .trailing)
  }

  func badge(_ attribution: Attribution, text: String? = nil) -> some View {
    HStack(spacing: 3) {
      badgeIcon(attribution)
      Text(text ?? attribution.smartBadgeLabel())
    }
    .font(.system(size: 10, weight: .medium))
    .padding(.horizontal, 6)
    .padding(.vertical, 1.5)
    .background(badgeColor(attribution).opacity(0.13), in: Capsule())
    .foregroundStyle(badgeColor(attribution))
    .lineLimit(1)
    .help(attribution.badgeLabel)
  }

  /// The installed app's icon at the leading edge of the badge; without one,
  /// an agent gets a monogram and cmux / a terminal a subtle SF Symbol.
  @ViewBuilder
  func badgeIcon(_ attribution: Attribution) -> some View {
    if let image = AppIcons.image(for: attribution.iconApps) {
      Image(nsImage: image)
        .resizable()
        .frame(width: 12, height: 12)
    } else if case .cmux = attribution {
      Image(systemName: "rectangle.split.3x1")
        .font(.system(size: 9))
    } else if case .terminal = attribution {
      Image(systemName: "terminal")
        .font(.system(size: 9))
    } else if case .harness(let name) = attribution {
      Monogram(label: name, size: 12)
    }
  }

  func badgeColor(_ attribution: Attribution) -> Color {
    switch attribution {
    case .cmux: return .purple
    case .harness, .terminal: return .teal
    case .system: return Color(nsColor: .tertiaryLabelColor)
    case .none: return .gray
    }
  }

  func rowHighlight(_ isHovered: Bool) -> some View {
    RoundedRectangle(cornerRadius: 6)
      .fill(Color.primary.opacity(isHovered ? 0.06 : 0))
      .padding(.horizontal, 4)
  }

  // MARK: - Actions

  func loadTooltip(_ entry: PortEntry, completion: @escaping @MainActor (String) -> Void) {
    monitor.commandLine(for: entry.pid) { command in
      // Same masking as the log: hovering a row on a screen share shouldn't
      // show the `--api-key=…` its command line was started with.
      completion(PierLog.redact(command))
    }
  }

  func openInBrowser(_ entry: PortEntry) {
    // NSWorkspace.open honors the user's default browser.
    if let url = entry.previewURL {
      NSWorkspace.shared.open(url)
    }
  }

  func copyAddress(_ entry: PortEntry) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString("localhost:\(entry.port)", forType: .string)
    copiedID = entry.id
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
      if copiedID == entry.id { copiedID = nil }
    }
  }

  func kill(_ entry: PortEntry) {
    monitor.terminate(entry.pid, expectedStart: entry.startTime)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
      if monitor.isAlive(entry.pid, expectedStart: entry.startTime) {
        pending = .forceKill(entry)
      }
    }
  }
}
