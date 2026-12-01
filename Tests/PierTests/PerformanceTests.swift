import Combine
import Foundation
import XCTest

@testable import Pier

/// Pins the performance and idle-CPU fixes: closed-panel quiescing, WebView
/// suspension, refresh memoization, concurrent activity assembly, cached cmux
/// config status, precomputed group scores, and LogTailer coalescing/dedupe.
final class PerformanceTests: XCTestCase {
  // MARK: - PreviewController suspend / resume

  @MainActor
  func testPreviewControllerSuspendUnloadsAndPreservesLastURL() {
    let controller = PreviewController()
    let target = URL(string: "http://127.0.0.1:5173")!
    controller.load(target)
    XCTAssertEqual(controller.state, .loading)
    XCTAssertFalse(controller.isSuspended)
    XCTAssertEqual(controller.lastURL, target)

    controller.suspend()
    XCTAssertTrue(controller.isSuspended)
    XCTAssertEqual(controller.state, .idle)
    XCTAssertEqual(controller.lastURL, target, "lastURL must survive suspend so reopen can reload")
    let blanking = controller.blankingNavigation

    // about:blank finishing while suspended must not flip state back to .loaded.
    controller.webView(controller.webView, didFinish: blanking)
    XCTAssertEqual(controller.state, .idle)

    // Idempotent when already suspended.
    controller.suspend()
    XCTAssertTrue(controller.isSuspended)

    // Fast close/reopen race: resume starts a new real load, then the late
    // about:blank navigation finishes — it must NOT mark the new load `.loaded`.
    controller.resume()
    XCTAssertFalse(controller.isSuspended)
    XCTAssertEqual(controller.state, .loading)
    controller.webView(controller.webView, didFinish: blanking)
    XCTAssertEqual(
      controller.state, .loading,
      "late about:blank completion must not falsely complete the resumed preview load")

    // Only the active navigation completing marks the preview `.loaded`.
    controller.webView(controller.webView, didFinish: controller.activeNavigation)
    XCTAssertEqual(controller.state, .loaded)
  }

  // MARK: - Closed-panel quiescing

  func testPanelActivityGateQuiescesWhenHiddenAndPreservesFixtureRenders() {
    // Standard live app: active only while visible.
    XCTAssertFalse(PortListView.isPanelActive(windowVisible: false, isFixture: false))
    XCTAssertTrue(PortListView.isPanelActive(windowVisible: true, isFixture: false))

    // Standard fixture PNG render (forcedState == nil, windowVisible == false): stays active.
    XCTAssertTrue(
      PortListView.isPanelActive(windowVisible: false, isFixture: true),
      "fixture PNG renders must stay active so baselines stay reproducible")

    // Live-close path exercised by `--probe-idle-cpu` (forcedState != nil, forcedPanelVisible == nil):
    // follows `windowVisible`.
    XCTAssertTrue(
      PortListView.isPanelActive(
        windowVisible: true, isFixture: true, forcedState: .loading, forcedPanelVisible: nil))
    XCTAssertFalse(
      PortListView.isPanelActive(
        windowVisible: false, isFixture: true, forcedState: .loading, forcedPanelVisible: nil),
      "closed panel must unmount live views and relative-date timers")

    // Old-behavior probe arm (forcedPanelVisible == true) keeps the bar mounted.
    XCTAssertTrue(
      PortListView.isPanelActive(
        windowVisible: false, isFixture: true, forcedState: .loading, forcedPanelVisible: true))
  }

  // MARK: - Precomputed activity group sorting

  func testPrecomputedActivityScoresPreserveGroupAndRowOrdering() {
    var history = UsageHistory()
    history.record([10: 5, 20: 90, 30: 100])
    let entries = [
      PortEntry(
        pid: 10, port: 3000, proto: .tcp, processName: "node", user: "dev",
        bindAddresses: ["127.0.0.1"], attribution: .harness("Cursor"),
        usage: Usage(cpu: 5, rssKB: 100_000)),
      PortEntry(
        pid: 20, port: 5173, proto: .tcp, processName: "node", user: "dev",
        bindAddresses: ["127.0.0.1"], attribution: .harness("Codex"),
        usage: Usage(cpu: 90, rssKB: 100_000)),
      PortEntry(
        pid: 30, port: 80, proto: .tcp, processName: "httpd", user: "root",
        bindAddresses: ["*"], attribution: .system,
        usage: Usage(cpu: 100, rssKB: 50_000)),
    ]
    let groups = PortMonitor.buildGroups(
      entries: entries, matching: "", sort: .activity, history: history)
    // Codex (hotter) floats above Cursor; System stays pinned last despite 100% CPU.
    XCTAssertEqual(groups.map(\.title), ["Codex", "Cursor", "System"])
  }

  // MARK: - Concurrent activity assembly

  func testAssembleActivityCombinesPrecollectedProbeResults() {
    let dockerOut = "web\tnginx:1.27\tUp 2 hours\t0.0.0.0:8080->80/tcp\n"
    let dockerResult = ProcessRunner.Result(
      stdout: dockerOut, stderr: "", exitCode: 0, timedOut: false)
    let appleResult = ProcessRunner.Result(
      stdout: "", stderr: "XPC connection error: Connection invalid", exitCode: 0, timedOut: false)
    let table = ProcessTable.parse("50 1 0.5 10000 claude\n101 50 1.2 40000 node\n")
    let fullPS = "101 dev node /Users/s/x/chrome-devtools-mcp/build/index.js\n"

    let snapshot = PortMonitor.assembleActivity(
      dockerInstalled: true, dockerResult: dockerResult,
      appleInstalled: true, appleResult: appleResult,
      table: table, cmux: nil, fullPS: fullPS)

    XCTAssertEqual(snapshot.dockerState, .ready)
    XCTAssertNil(snapshot.dockerFault)
    XCTAssertEqual(snapshot.appleState, .unreachable)
    XCTAssertEqual(snapshot.entries.filter { $0.kind == .docker }.map(\.name), ["web"])
    XCTAssertEqual(snapshot.entries.filter { $0.kind == .apple }.count, 0)
    XCTAssertEqual(snapshot.entries.filter { $0.kind == .mcp }.map(\.name), ["Chrome DevTools"])
  }

  func testAssembleActivityHandlesMissingCLIs() {
    let snapshot = PortMonitor.assembleActivity(
      dockerInstalled: false, dockerResult: nil,
      appleInstalled: false, appleResult: nil,
      table: ProcessTable.parse(""), cmux: nil, fullPS: "")
    XCTAssertEqual(snapshot.dockerState, .cliMissing)
    XCTAssertEqual(snapshot.appleState, .cliMissing)
    XCTAssertTrue(snapshot.entries.isEmpty)
  }

  // MARK: - MonitorAssembly memoization

  func testMonitorAssemblyMemoizesTerminalAndProjectLookupsPerRefresh() {
    let lsof = """
      COMMAND   PID  USER FD TYPE DEVICE SIZE/OFF NODE NAME
      node     9122  dev  20u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
      node     9122  dev  21u IPv4 0x2 0t0 TCP 127.0.0.1:3001 (LISTEN)
      node     9122  dev  22u IPv4 0x3 0t0 TCP 127.0.0.1:3002 (LISTEN)
      node     9123  dev  23u IPv4 0x4 0t0 TCP 127.0.0.1:3003 (LISTEN)
      """
    let psTable = """
      100    1 0.0 10000 ghostty
      101  100 0.0  2000 login
      102  101 0.0  4000 zsh
      9122 102 1.0 50000 node
      9123 102 1.0 50000 node
      """
    let psCommands = """
      9122 dev node /Users/dev/app/vite.js
      9123 dev node /Users/dev/app/server.js
      """
    let home = NSHomeDirectory()
    let appDir = home + "/code/sample-app"

    // Thread-safe counters for `@Sendable` closures.
    final class Counter: @unchecked Sendable {
      var terminalCalls: [Int32: Int] = [:]
      var projectCalls: [String: Int] = [:]
    }
    let counter = Counter()

    let assembled = MonitorAssembly.ports(
      from: ProbeOutput(
        sockets: lsof, processTable: psTable, commandLines: psCommands, cmux: nil,
        terminalInfo: { pid in
          counter.terminalCalls[pid, default: 0] += 1
          return TerminalSessionInfo(tty: "ttys001", directory: appDir)
        },
        projectInfo: { dir in
          counter.projectCalls[dir, default: 0] += 1
          return nil  // also verifies nil results are cached, not re-probed
        }))

    XCTAssertEqual(assembled.entries.count, 4)
    XCTAssertEqual(
      counter.terminalCalls[102], 1, "shared terminal leader should be read once across 4 ports")
    XCTAssertEqual(
      counter.terminalCalls[9122], 1, "3 ports on pid 9122 should query libproc once")
    XCTAssertEqual(counter.terminalCalls[9123], 1)
    XCTAssertEqual(
      counter.projectCalls[appDir], 1, "nil project lookups must be memoized per directory")
  }

  // MARK: - CmuxStatus cached configured mode

  func testCmuxStatusUsesProvidedConfiguredMode() {
    XCTAssertEqual(
      CmuxStatus.accessDenied.hint(configuredMode: "allowAll"),
      CmuxAccess.deniedHint(configuredMode: "allowAll"))
    XCTAssertEqual(
      CmuxStatus.accessDenied.hint(configuredMode: "cmuxOnly"),
      CmuxAccess.deniedHint(configuredMode: "cmuxOnly"))
    XCTAssertEqual(
      CmuxStatus.accessDenied.detail(configuredMode: "allowAll"),
      CmuxAccess.deniedDetail(configuredMode: "allowAll"))
    XCTAssertNil(CmuxStatus.notRunning.hint(configuredMode: "allowAll"))
    XCTAssertNil(CmuxStatus.connected(workspaces: 2).detail(configuredMode: "allowAll"))
  }

  // MARK: - LogTailer coalescing and snapshot deduplication

  @MainActor
  func testLogTailerCoalescesStreamChunksIntoOnePublish() {
    let tailer = LogTailer()
    var emissions = 0
    let flushed = expectation(description: "scheduled coalesced flush runs on main queue")
    let cancellable = tailer.objectWillChange.sink {
      emissions += 1
      flushed.fulfill()
    }
    defer { cancellable.cancel() }

    tailer.enqueueChunk("line 1\n")
    tailer.enqueueChunk("line 2\n")
    tailer.enqueueChunk("line 3\n")
    XCTAssertTrue(tailer.lines.isEmpty, "chunks stay buffered until the coalesced flush")
    XCTAssertEqual(emissions, 0)

    // Exercise the real scheduled DispatchQueue.main.asyncAfter coalescing path.
    wait(for: [flushed], timeout: 1.0)
    XCTAssertEqual(tailer.lines, ["line 1", "line 2", "line 3"])
    XCTAssertEqual(emissions, 1, "all buffered chunks should publish in a single update")
  }

  @MainActor
  func testLogTailerIgnoresStaleCallbacksAfterStop() {
    let tailer = LogTailer()
    let oldGeneration = tailer.generation
    tailer.applySnapshot(lines: ["initial"], exitCode: 0)
    XCTAssertEqual(tailer.state, .reading)

    // Stopping bumps the generation token so queued tasks from the old stream
    // cannot re-arm the flush timer or corrupt a subsequent session.
    tailer.stop()
    XCTAssertNotEqual(tailer.generation, oldGeneration)

    var emissions = 0
    let cancellable = tailer.objectWillChange.sink { emissions += 1 }
    defer { cancellable.cancel() }

    tailer.enqueueChunk("stale chunk\n", generation: oldGeneration)
    tailer.finishStream(generation: oldGeneration)
    tailer.flushPendingChunks(generation: oldGeneration)

    // Give the coalescing interval a chance to fire if a timer had been armed.
    RunLoop.current.run(until: Date().addingTimeInterval(LogTailer.streamCoalesceInterval * 2))
    XCTAssertEqual(tailer.lines, ["initial"])
    XCTAssertEqual(tailer.state, .idle)
    XCTAssertEqual(emissions, 0, "stale callbacks must neither buffer nor schedule flushes")
  }

  @MainActor
  func testLogTailerSkipsPublishWhenSnapshotUnchanged() {
    let tailer = LogTailer()
    tailer.applySnapshot(lines: ["ready", "listening on :3000"], exitCode: 0)
    XCTAssertEqual(tailer.state, .reading)

    var emissions = 0
    let cancellable = tailer.objectWillChange.sink { emissions += 1 }
    defer { cancellable.cancel() }

    // Identical snapshot every 2 s must not trigger any view invalidation.
    tailer.applySnapshot(lines: ["ready", "listening on :3000"], exitCode: 0)
    XCTAssertEqual(emissions, 0)

    // New line triggers a single update.
    tailer.applySnapshot(lines: ["ready", "listening on :3000", "GET / 200"], exitCode: 0)
    XCTAssertEqual(emissions, 1)
    XCTAssertEqual(tailer.lines.count, 3)
  }

  // MARK: - Fast-path ANSI stripping

  func testStripANSIFastPathAndMixedSequences() {
    XCTAssertEqual(LogText.stripANSI(""), "")
    XCTAssertEqual(LogText.stripANSI("plain log line 200 OK"), "plain log line 200 OK")
    XCTAssertEqual(
      LogText.stripANSI("\u{1B}[31mERROR\u{1B}[0m \u{1B}[1mboom\u{1B}[0m"), "ERROR boom")
    // Bare ESC without '[' stays untouched instead of failing.
    XCTAssertEqual(LogText.stripANSI("a\u{1B}b"), "a\u{1B}b")
  }
}
