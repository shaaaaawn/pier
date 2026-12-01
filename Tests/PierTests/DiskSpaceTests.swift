import Foundation
import XCTest

@testable import Pier

final class DiskSpaceTests: XCTestCase {
  /// Base-10, like Finder and `df -H` — not the binary units RAM uses.
  func testFormatUsesFindersUnits() {
    XCTAssertEqual(DiskSpace.format(88_700_000_000), "89 GB")
    XCTAssertEqual(DiskSpace.format(999_000_000_000), "999 GB")
    XCTAssertEqual(DiskSpace.format(1_250_000_000_000), "1.2 TB")
  }

  /// Under 10 GB a gigabyte is a real share of what's left, so it gets a
  /// decimal: the dev machine at 1.16 GB read "1 GB".
  func testFormatShowsADecimalWhenLow() {
    XCTAssertEqual(DiskSpace.format(1_160_000_000), "1.2 GB")
    XCTAssertEqual(DiskSpace.format(9_940_000_000), "9.9 GB")
    XCTAssertEqual(DiskSpace.format(10_400_000_000), "10 GB")
  }

  private func disk(free: UInt64, purgeable: UInt64? = nil) -> DiskSnapshot {
    DiskSnapshot(
      free: free, total: 494_400_000_000, availableIncludingPurgeable: purgeable.map { free + $0 })
  }

  func testLevelThresholds() {
    XCTAssertEqual(disk(free: 88_700_000_000).level, .normal)
    XCTAssertEqual(disk(free: 20_000_000_000).level, .normal)
    XCTAssertEqual(disk(free: 19_900_000_000).level, .warning)
    XCTAssertEqual(disk(free: 5_000_000_000).level, .warning)
    XCTAssertEqual(disk(free: 1_160_000_000).level, .critical)
  }

  /// Purgeable space is freed on demand, so a disk full of it isn't urgent.
  func testPurgeableSpaceCountsTowardTheLevel() {
    XCTAssertEqual(disk(free: 3_000_000_000, purgeable: 40_000_000_000).level, .normal)
    XCTAssertEqual(disk(free: 3_000_000_000, purgeable: 5_000_000_000).level, .warning)
  }

  func testTooltipSaysWhyWhenLow() {
    XCTAssertTrue(MemoryFormat.diskTooltip(disk(free: 1_160_000_000)).contains("Almost full"))
    XCTAssertTrue(MemoryFormat.diskTooltip(disk(free: 14_000_000_000)).contains("Low on space"))
    XCTAssertFalse(MemoryFormat.diskTooltip(disk(free: 88_700_000_000)).contains("Low"))
  }

  /// Crossing a threshold must republish even when the figure reads the same.
  func testDisplayKeyChangesWithLevel() {
    XCTAssertNotEqual(
      disk(free: 20_400_000_000).displayKey, disk(free: 19_600_000_000).displayKey)
  }

  /// Finder counts purgeable space as available; the tooltip says so, so Pier
  /// never appears to disagree with it.
  func testTooltipShowsFindersFigureOnlyWhenItDiffers() {
    let withPurgeable = DiskSnapshot(
      free: 88_700_000_000, total: 494_400_000_000, availableIncludingPurgeable: 91_900_000_000)
    XCTAssertTrue(
      MemoryFormat.diskTooltip(withPurgeable).contains("92 GB available incl. purgeable"))
    let same = DiskSnapshot(
      free: 88_700_000_000, total: 494_400_000_000, availableIncludingPurgeable: nil)
    XCTAssertFalse(MemoryFormat.diskTooltip(same).contains("purgeable"))
  }

  /// Whole gigabytes are what's drawn above 10 GB, so sub-GB churn there
  /// must not republish.
  func testDisplayKeyIgnoresSubGigabyteChurn() {
    let a = DiskSnapshot(
      free: 88_700_000_000, total: 494_400_000_000, availableIncludingPurgeable: nil)
    var b = a
    b.free = 88_900_000_000
    XCTAssertEqual(a.displayKey, b.displayKey)
    b.free = 87_100_000_000
    XCTAssertNotEqual(a.displayKey, b.displayKey)
  }

  func testLiveReadIsPlausible() throws {
    let d = try XCTUnwrap(DiskSpace.read())
    XCTAssertGreaterThan(d.total, 0)
    XCTAssertLessThanOrEqual(d.free, d.total)
  }

  @MainActor
  func testFixedMonitorCarriesItsDisk() {
    let disk = DiskSnapshot(free: 1, total: 2, availableIncludingPurgeable: nil)
    let mem = MemorySnapshot(
      total: 1, app: 0, wired: 0, compressed: 0, cached: 0, swapUsed: 0, swapTotal: 0,
      pressure: .normal, swapoutsPerSecond: nil)
    XCTAssertEqual(MemoryMonitor(fixed: mem, disk: disk).disk, disk)
  }
}
