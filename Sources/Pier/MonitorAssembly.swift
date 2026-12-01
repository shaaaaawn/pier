import Foundation

/// Everything one refresh read from the outside world, as plain values.
///
/// Splitting this out is what makes assembly testable. `refresh()` used to run
/// five `ProcessRunner` calls and then wire their results together inside the
/// same async closure — so the interesting decisions (which process owns a
/// port, whose harness spawned it, which cmux surface to read logs from) could
/// only be exercised by running the real binaries on a real machine.
struct ProbeOutput {
  /// `lsof +c 0 -nP -iTCP -sTCP:LISTEN -iUDP` — one call, both protocols.
  var sockets: String = ""
  /// `ps -axo pid=,ppid=,%cpu=,rss=,ucomm=`
  var processTable: String = ""
  /// `ps -axo pid=,user=,command=` — full command lines, needed for
  /// path-based harness attribution and MCP detection.
  var commandLines: String = ""
  /// nil when cmux isn't installed or refused the socket.
  var cmux: CmuxSnapshot?
  /// tty + working directory of a terminal tab's session leader. libproc in a
  /// real refresh; tests and fixtures supply a table or nothing.
  var terminalInfo: @Sendable (Int32) -> TerminalSessionInfo? = { _ in nil }
  /// A directory → its project (manifest name, root). Disk reads in a real
  /// refresh; nothing in tests and fixtures unless they supply a table.
  var projectInfo: @Sendable (String) -> ProjectInfo? = { _ in nil }
}

/// The assembled result, plus the intermediate tables the caller still needs.
struct AssembledPorts {
  var entries: [PortEntry]
  var table: ProcessTable
  var commands: [Int32: String]
}

/// Pure assembly: raw command output in, finished rows out. No processes, no
/// clock, no globals — the same contract the individual parsers already keep,
/// applied one level up.
enum MonitorAssembly {
  static func ports(from probe: ProbeOutput) -> AssembledPorts {
    var entries = PortMonitor.buildEntries(sockets: probe.sockets)
    let table = ProcessTable.parse(probe.processTable)
    let commands = PortMonitor.parseCommands(probe.commandLines)

    // One cache per refresh, shared by every entry: their ancestor chains
    // overlap heavily. Built here and dropped with this call, so a reused pid
    // can never inherit a stale label.
    let labels = CommandLabelCache(commands)
    // Memoize ancestor chains and libproc terminal lookups per pid for this
    // refresh: a single process (workerd, Cursor, node) often holds several
    // ports, and each dev-server entry previously walked its chain 4 times and
    // re-queried libproc per port.
    var chainsByPid: [Int32: [ProcessTable.Proc]] = [:]
    var terminalCache: [Int32: TerminalSessionInfo?] = [:]
    let readTerminal: (Int32) -> TerminalSessionInfo? = { pid in
      if let cached = terminalCache[pid] { return cached }
      let info = probe.terminalInfo(pid)
      terminalCache[pid] = .some(info)
      return info
    }
    func chain(for pid: Int32) -> [ProcessTable.Proc] {
      if let cached = chainsByPid[pid] { return cached }
      let built = table.chain(from: pid)
      chainsByPid[pid] = built
      return built
    }

    for i in entries.indices {
      let entryChain = chain(for: entries[i].pid)
      entries[i].attribution = Attributor.attribute(
        entry: entries[i], table: table, cmux: probe.cmux, labels: labels,
        chain: entryChain, terminalInfo: readTerminal)
      entries[i].usage = table.usage(for: entries[i].pid)
      // Kept alongside the label so the log panel can read that surface's
      // scrollback — the only way a dev server's own output is readable from
      // outside the terminal running it.
      entries[i].cmuxSurfaceRef =
        probe.cmux?.surfaceHit(chain: entryChain.map(\.pid))?.ref
    }
    // Dev servers: one project lookup per directory per refresh — several
    // ports usually share a project.
    var projects: [String: ProjectInfo?] = [:]
    let dev = entries.map { entry in
      DevServers.classify(
        port: entry.port, chain: chain(for: entry.pid), commands: commands,
        directory: { readTerminal($0)?.directory },
        project: { dir in
          if let cached = projects[dir] { return cached }
          let info = probe.projectInfo(dir)
          projects[dir] = .some(info)
          return info
        })
    }
    for (i, server) in DevServers.disambiguate(dev).enumerated() {
      entries[i].dev = server
      if server != nil {
        entries[i].detached = DevServers.isDetached(
          chain: chain(for: entries[i].pid), attribution: entries[i].attribution)
      }
    }
    return AssembledPorts(entries: entries, table: table, commands: commands)
  }

  /// One CPU sample per pid Pier is showing, so every row's sparkline has a
  /// series. Ports and activity rows both contribute; a pid in both is read
  /// once from the same table, so the two can't disagree.
  static func cpuReadings(
    entries: [PortEntry], activity: [ActivityEntry], table: ProcessTable
  ) -> [Int32: Double] {
    var readings: [Int32: Double] = [:]
    for entry in entries {
      readings[entry.pid] = table.byPid[entry.pid]?.cpu ?? 0
    }
    for item in activity {
      // A simulator's pid is its launchd_sim, which idles near zero; the row
      // reports the whole device, so its sparkline has to plot that too.
      if item.kind == .simulator, let pid = item.pids.first, let usage = item.usage {
        readings[pid] = usage.cpu
        continue
      }
      for pid in item.pids { readings[pid] = table.byPid[pid]?.cpu ?? 0 }
    }
    return readings
  }
}
