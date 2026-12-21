import XCTest

@testable import parrot

/// The spool is what a crash leaves behind, so its contract is what the next
/// launch finds: every unfinished take, once, with its audio intact.
final class TakeSpoolTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("parrot-spool-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testUnfinishedTakeIsRecoveredWithItsAudio() throws {
        let spool = TakeSpool(directory: directory)
        _ = spool.begin()
        spool.append([0.1, -0.2])
        spool.append([0.3])
        // The run quit mid-take.
        spool.flush()

        let next = TakeSpool(directory: directory)
        let claimed = next.claimLeftovers()
        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(try TakeSpool.read(XCTUnwrap(claimed.first)), [0.1, -0.2, 0.3])
    }

    func testPartialTrailingSampleIsDropped() throws {
        let url = directory.appendingPathComponent("1.\(TakeSpool.fileExtension)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = [Float(0.5)].withUnsafeBytes { Data($0) }
        data.append(contentsOf: [0x01, 0x02])  // a write cut short
        try data.write(to: url)

        XCTAssertEqual(try TakeSpool.read(url), [0.5])
    }

    func testRemovedTakeIsNotRecovered() {
        let spool = TakeSpool(directory: directory)
        let take = spool.begin()
        spool.append([0.1])
        spool.finish()
        spool.remove(take)
        spool.flush()

        XCTAssertTrue(TakeSpool(directory: directory).claimLeftovers().isEmpty)
    }

    /// A take whose recovery crashed the run is dropped, not retried at every
    /// launch.
    func testInterruptedRecoveryIsNotRetried() {
        let spool = TakeSpool(directory: directory)
        _ = spool.begin()
        spool.append([0.1])
        spool.flush()

        XCTAssertEqual(TakeSpool(directory: directory).claimLeftovers().count, 1)
        // Never removed: that recovery died.
        XCTAssertTrue(TakeSpool(directory: directory).claimLeftovers().isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}
