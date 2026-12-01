import SwiftUI
import WebKit

/// Owns the WKWebView and load state for one inline port preview.
@MainActor
final class PreviewController: NSObject, ObservableObject, WKNavigationDelegate {
  enum LoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
  }

  static let timeout: TimeInterval = 10

  @Published private(set) var state: LoadState = .idle
  /// True while the panel is closed and the webview has been unloaded to
  /// `about:blank` so offscreen JS/WebGL/HMR stops burning CPU.
  private(set) var isSuspended = false
  /// The navigation for the latest `load(_:)`, cleared once it settles or on
  /// `suspend()`. Used to ignore callbacks from earlier navigations.
  private(set) var activeNavigation: WKNavigation?
  /// The `about:blank` navigation started by `suspend()`. A fast close/reopen
  /// can deliver its `didFinish` *after* `resume()` has cleared `isSuspended`
  /// and started a new load; tracking it prevents it from falsely marking the
  /// resumed preview `.loaded`.
  private(set) var blankingNavigation: WKNavigation?
  /// Non-persistent store: a previewed dev server's cookies, localStorage and
  /// caches would otherwise be written into Pier's container and outlive the
  /// preview. Nothing a preview loads should survive it.
  let webView: WKWebView = {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    return WKWebView(frame: .zero, configuration: configuration)
  }()
  private(set) var lastURL: URL?
  private var timeoutItem: DispatchWorkItem?
  /// The URL Pier asked for. Navigation away from it — another host, or on
  /// loopback another port — is refused; see `PreviewNavigationPolicy`.
  private var expected: URL?

  override init() {
    super.init()
    webView.navigationDelegate = self
  }

  func load(_ url: URL) {
    isSuspended = false
    lastURL = url
    expected = url
    state = .loading
    scheduleTimeout()
    activeNavigation = webView.load(URLRequest(url: url))
  }

  func reload() {
    if let url = lastURL { load(url) }
  }

  /// Unload the active page when the panel hides or the drawer collapses so
  /// rAF loops, timers, WebGL, and HMR sockets stop running in WebKit's helper
  /// processes while nobody can see the card. `lastURL` stays intact for
  /// `resume()`.
  func suspend() {
    guard !isSuspended else { return }
    isSuspended = true
    timeoutItem?.cancel()
    timeoutItem = nil
    activeNavigation = nil
    webView.stopLoading()
    blankingNavigation = webView.loadHTMLString("", baseURL: nil)
    state = .idle
  }

  /// Reload `lastURL` when the panel becomes visible again after `suspend()`.
  func resume() {
    guard isSuspended else { return }
    isSuspended = false
    reload()
  }

  /// Give the page a desktop-width layout viewport. pageZoom reflows (unlike
  /// `magnification`, which only scales visually and clips), so a 1280px
  /// target makes responsive sites choose their desktop breakpoint. Applied
  /// before load so the first layout is already at the right width.
  func applyViewport(_ viewport: PreviewViewport, cardWidth: CGFloat) {
    let zoom = viewport.zoom(cardWidth: cardWidth)
    guard abs(webView.pageZoom - zoom) > 0.001 else { return }
    webView.pageZoom = zoom
  }

  /// Debug: report the CSS viewport the page actually sees.
  func probeViewport(_ completion: @escaping (String) -> Void) {
    webView.evaluateJavaScript(
      "JSON.stringify({innerWidth: window.innerWidth, innerHeight: window.innerHeight})"
    ) { result, error in
      completion(result as? String ?? error?.localizedDescription ?? "nil")
    }
  }

  private func scheduleTimeout() {
    timeoutItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.state == .loading else { return }
      self.activeNavigation = nil
      self.webView.stopLoading()
      self.state = .failed("Timed out after \(Int(Self.timeout))s")
    }
    timeoutItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout, execute: item)
  }

  private func shouldIgnore(_ navigation: WKNavigation?) -> Bool {
    if isSuspended { return true }
    if let blanking = blankingNavigation, let navigation, navigation === blanking {
      blankingNavigation = nil
      return true
    }
    if let active = activeNavigation, let navigation, navigation !== active {
      return true
    }
    return false
  }

  private func fail(_ error: Error, navigation: WKNavigation?) {
    // stopLoading() (timeout, reload race, suspend) surfaces as a cancelled error.
    if shouldIgnore(navigation) || (error as NSError).code == NSURLErrorCancelled { return }
    if let active = activeNavigation, navigation === active { activeNavigation = nil }
    timeoutItem?.cancel()
    state = .failed(error.localizedDescription)
  }

  /// The previewed page is untrusted: it's whatever is listening on a port,
  /// which may well be something an agent started. Left unrestricted, a single
  /// `location = "https://attacker.example"` would turn Pier into an outbound
  /// HTTP client for an arbitrary host and break the no-network posture.
  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.cancel)
      return
    }
    guard PreviewNavigationPolicy.allows(url, expected: expected) else {
      PierLog.shared.log("preview blocked navigation to \(url.host ?? url.scheme ?? "?")")
      // If the *first* load is what got redirected away, the user would be left
      // watching a spinner forever, so say what happened.
      if state == .loading {
        timeoutItem?.cancel()
        state = .failed("Blocked navigation to \(url.host ?? url.scheme ?? "another host")")
      }
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !shouldIgnore(navigation) else { return }
    if let active = activeNavigation, navigation === active { activeNavigation = nil }
    timeoutItem?.cancel()
    state = .loaded
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    fail(error, navigation: navigation)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    fail(error, navigation: navigation)
  }
}

struct WebViewRepresentable: NSViewRepresentable {
  let controller: PreviewController

  func makeNSView(context: Context) -> WKWebView {
    controller.webView
  }

  func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// Debug hook for `--probe-idle-cpu`, which has to reproduce a state the
/// fixture PNGs deliberately never reach: a preview stuck mid-load inside a
/// panel that has been closed. Fixture renders pin the preview to `.loaded`
/// (a live WKWebView would make them non-deterministic), so there is otherwise
/// no way to get an animating bar into an offscreen window. nil in normal runs.
///
/// The two are independent on purpose. Forcing the state is unavoidable —
/// fixtures pin `.loaded` and there is no other way to get an animating bar
/// into an offscreen window. Forcing visibility is *optional*, so the probe
/// can leave it nil and drive `PortMonitor.windowVisible` instead — which is
/// the branch the real panel uses, and therefore the one worth grading.
/// (Not `PreviewProbe`: that name belongs to `--probe-preview`.)
enum PreviewIdleState {
  nonisolated(unsafe) static var forcedState: PreviewController.LoadState?
  nonisolated(unsafe) static var forcedPanelVisible: Bool?
}

/// Quiet 2pt Safari-style indeterminate progress bar for the card top.
private struct IndeterminateBar: View {
  @State private var phase: CGFloat = 0.2

  var body: some View {
    GeometryReader { geo in
      Capsule()
        .fill(Color.accentColor.opacity(0.85))
        .frame(width: geo.size.width * 0.3, height: 2)
        .offset(x: phase * geo.size.width)
        .onAppear {
          withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
            phase = 1.0
          }
        }
    }
    .frame(height: 2)
    .clipped()
  }
}

/// Icon button with a hover background, matching the row-action style.
private struct PreviewIconButton: View {
  let symbol: String
  let help: String
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .frame(width: 22, height: 20)
        .background(
          Color.primary.opacity(hovering ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 5))
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help(help)
  }
}

/// Inline preview expanded under a port row: address-bar pill (host:port,
/// click-to-copy, reload, open external) above a bordered browser card with
/// a quiet loading bar and a proper error state.
struct PortPreviewView: View {
  let entry: PortEntry
  /// Fixture hook: when set, skips the live WKWebView and renders this state
  /// with static placeholder content (for --render-fixture-preview).
  var fixtureState: PreviewController.LoadState? = nil
  /// Card width in points, used for the pageZoom → viewport math.
  var cardWidth: CGFloat = PortListView.panelWidth - 24
  /// False while the panel is hidden, which **removes** the loading bar rather
  /// than merely hiding it.
  ///
  /// `orderOut` does not quiesce SwiftUI: the view graph stays live, and a
  /// `repeatForever` animation inside it keeps requesting display-cycle frames
  /// process-wide. The animation itself is nearly free — the cost is that every
  /// frame relayouts the whole panel. Measured on a closed panel with one
  /// expanded preview: 38.8% CPU, ~4.4ms of layout per 16.7ms frame, forever.
  ///
  /// Dropping the view is what stops it. Setting a flag inside `IndeterminateBar`
  /// would not — a running `repeatForever` survives its value being reassigned.
  /// Defaults to true so fixture renders (which have no panel) still show it.
  var panelVisible: Bool = true

  @StateObject private var controller = PreviewController()
  @State private var urlCopied = false
  /// Preferred CSS viewport, remembered across expands and launches.
  @AppStorage("previewViewport") private var viewportRaw = PreviewViewport.desktop.rawValue

  private var viewport: PreviewViewport {
    PreviewViewport(rawValue: viewportRaw) ?? .desktop
  }

  private var state: PreviewController.LoadState {
    fixtureState ?? controller.state
  }

  var body: some View {
    VStack(spacing: 6) {
      addressBar
      browserCard
    }
    .padding(.horizontal, 12)
    .padding(.bottom, 8)
    .padding(.top, 2)
    .onAppear {
      guard fixtureState == nil, panelVisible, let url = entry.previewURL else { return }
      controller.applyViewport(viewport, cardWidth: cardWidth)
      controller.load(url)
    }
    .onDisappear {
      guard fixtureState == nil else { return }
      controller.suspend()
    }
    .onChange(of: panelVisible) { visible in
      guard fixtureState == nil else { return }
      if visible {
        controller.applyViewport(viewport, cardWidth: cardWidth)
        if controller.lastURL == nil, let url = entry.previewURL {
          controller.load(url)
        } else {
          controller.resume()
        }
      } else {
        controller.suspend()
      }
    }
    .onChange(of: viewportRaw) { _ in
      guard fixtureState == nil else { return }
      controller.applyViewport(viewport, cardWidth: cardWidth)
    }
    // A panel resize changes the card width, so the zoom must be recomputed to
    // keep hitting the requested CSS viewport.
    .onChange(of: cardWidth) { _ in
      guard fixtureState == nil else { return }
      controller.applyViewport(viewport, cardWidth: cardWidth)
    }
  }

  // MARK: - Address bar

  private var addressBar: some View {
    HStack(spacing: 6) {
      Button {
        copyURL()
      } label: {
        HStack(spacing: 5) {
          Image(systemName: urlCopied ? "checkmark" : "globe")
            .font(.system(size: 10))
            .foregroundStyle(urlCopied ? .green : .secondary)
          Text(entry.previewDisplayAddress ?? "")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .buttonStyle(.plain)
      .help("Copy \(entry.previewURL?.absoluteString ?? "")")
      Spacer(minLength: 6)
      viewportPicker
      PreviewIconButton(symbol: "arrow.clockwise", help: "Reload") {
        controller.reload()
      }
      PreviewIconButton(symbol: "arrow.up.forward.square", help: "Open in default browser") {
        openExternal()
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    .overlay(
      RoundedRectangle(cornerRadius: 6)
        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
    )
  }

  /// Compact viewport-width menu (1280 / 1440 / 1024 / Fit).
  private var viewportPicker: some View {
    Menu {
      ForEach(PreviewViewport.allCases) { option in
        Button {
          viewportRaw = option.rawValue
        } label: {
          if option == viewport {
            Label(option.label, systemImage: "checkmark")
          } else {
            Text(option.label)
          }
        }
      }
    } label: {
      HStack(spacing: 3) {
        Image(systemName: "macwindow")
          .font(.system(size: 9))
        Text(viewport.label)
          .font(.system(size: 10, weight: .medium, design: .monospaced))
      }
      .foregroundStyle(.secondary)
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help(viewport.help)
  }

  // MARK: - Browser card

  private var browserCard: some View {
    ZStack(alignment: .top) {
      webContent
      // Only while a load is actually in flight, and only while the panel is
      // on screen. Both halves are load-bearing, and the second one is the
      // expensive half — see `panelVisible`.
      //
      // `.idle` used to show the bar too, which meant a preview whose entry
      // lost its URL (so `onAppear` never called `load`) sat "loading" forever.
      if state == .loading, panelVisible {
        IndeterminateBar()
      }
    }
    .frame(maxWidth: .infinity)
    // Monitor-shaped: 16:10 for the desktop presets, so the scaled-down page
    // has the proportions it was designed for.
    .frame(height: (cardWidth * viewport.aspect).rounded())
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
    )
  }

  @ViewBuilder
  private var webContent: some View {
    switch state {
    case .failed(let message):
      errorContent(message)
    default:
      if fixtureState != nil {
        placeholderContent
      } else if panelVisible {
        WebViewRepresentable(controller: controller)
      } else {
        Color.clear
      }
    }
  }

  /// Static stand-in for web content so fixture renders can show the chrome.
  private var placeholderContent: some View {
    ZStack {
      LinearGradient(
        colors: [Color(white: 0.17), Color(white: 0.11)],
        startPoint: .top, endPoint: .bottom
      )
      VStack(alignment: .leading, spacing: 10) {
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.primary.opacity(0.14))
          .frame(width: 140, height: 10)
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.primary.opacity(0.08))
          .frame(height: 7)
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.primary.opacity(0.08))
          .frame(width: 220, height: 7)
        RoundedRectangle(cornerRadius: 6)
          .fill(Color.primary.opacity(0.06))
          .frame(height: 120)
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.primary.opacity(0.08))
          .frame(width: 180, height: 7)
      }
      .padding(16)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
  }

  private func errorContent(_ message: String) -> some View {
    VStack(spacing: 8) {
      Image(systemName: "network.slash")
        .font(.system(size: 20))
        .foregroundStyle(.tertiary)
      Text("No web preview available")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
      Text(message)
        .font(.system(size: 10))
        .foregroundStyle(.tertiary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.primary.opacity(0.03))
  }

  // MARK: - Actions

  private func copyURL() {
    guard let url = entry.previewURL else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.absoluteString, forType: .string)
    urlCopied = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
      urlCopied = false
    }
  }

  private func openExternal() {
    // NSWorkspace.open honors the user's default browser.
    if let url = entry.previewURL {
      NSWorkspace.shared.open(url)
    }
  }
}
