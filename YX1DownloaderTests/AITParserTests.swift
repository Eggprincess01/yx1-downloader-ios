import XCTest
@testable import YX1Downloader

final class AITParserTests: XCTestCase {
    func testParseDirectoryResponsePlainAndHTMLWrapped() {
        let sample = """
        <html><body><pre>
        /SD/Normal/F/FILE261212-000001-000224F.TS BAD 85524480 RW 2026-12-12 00:00:01 /SD/Normal/F/FILE261212-000101-000225F.TS OK 93400000 RW 2026-12-12 00:01:01
        </pre></body></html>
        """

        let parsed = AITParser.parseDirectoryResponse(sample)
        XCTAssertEqual(parsed.count, 2)

        XCTAssertEqual(parsed[0].path, "/SD/Normal/F/FILE261212-000001-000224F.TS")
        XCTAssertEqual(parsed[0].statusFlag, "BAD")
        XCTAssertEqual(parsed[0].sizeBytes, 85524480)
        XCTAssertEqual(parsed[0].camera, .front)
        XCTAssertEqual(parsed[0].sequenceNumber, "000224")
        XCTAssertEqual(parsed[0].dateString, "2026-12-12")
        XCTAssertEqual(parsed[0].timeString, "00:00:01")

        XCTAssertEqual(parsed[1].sequenceNumber, "000225")
        XCTAssertEqual(parsed[1].sizeBytes, 93400000)
    }

    func testParseDirectoryResponseXMLTagsBetweenFields() {
        let xmlSample = """
        <?xml version="1.0" encoding="UTF-8" ?>
        <DCIM>
          <file>
            <name>/SD/Normal/F/FILE261212-000001-000224F.TS</name>
            <format>BAD</format>
            <size>85524480</size>
            <attr>RW</attr>
            <time>2026-12-12 00:00:01</time>
          </file>
          <file>
            <name>/SD/Normal/F/FILE261212-000101-000225F.TS</name>
            <size>93400000</size>
            <time>2026-12-12 00:01:01</time>
          </file>
        </DCIM>
        """

        let parsed = AITParser.parseDirectoryResponse(xmlSample)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].sizeBytes, 85524480)
        XCTAssertEqual(parsed[0].sequenceNumber, "000224")
        XCTAssertEqual(parsed[1].sequenceNumber, "000225")
    }

    func testDeriveRearPath() {
        let front = "/SD/Normal/F/FILE261212-000001-000224F.TS"
        let rear = AITParser.deriveRearPath(from: front)
        XCTAssertEqual(rear, "/SD/Normal/R/FILE261212-000001-000224R.TS")
    }

    func testCrossDayAndOverlapFiltering() {
        let raw = """
        /SD/Normal/F/FILE261211-235930-000223F.TS OK 50000000 RW 2026-12-11 23:59:30
        /SD/Normal/F/FILE261212-000001-000224F.TS BAD 85524480 RW 2026-12-12 00:00:01
        /SD/Normal/F/FILE261212-020030-000268F.TS OK 50000000 RW 2026-12-12 02:00:30
        """
        let paired = AITParser.parseDirectoryResponse(raw).map {
            PairedVideoItem(front: $0, rear: nil, rearCheckState: .unchecked)
        }

        let start = AITParser.dateTimeFormatter.date(from: "2026-12-12 00:00:00")!
        let end = AITParser.dateTimeFormatter.date(from: "2026-12-12 02:00:00")!

        let strict = AITParser.filterVideos(paired, startDate: start, endDate: end, includeOverlapping: false)
        XCTAssertEqual(strict.count, 1)
        XCTAssertEqual(strict.first?.sequenceNumber, "000224")

        let overlap = AITParser.filterVideos(paired, startDate: start, endDate: end, includeOverlapping: true)
        XCTAssertEqual(overlap.count, 2)
        XCTAssertEqual(overlap.map(\.sequenceNumber), ["000223", "000224"])
    }

    func testNetworkDiscoveryCandidatesAndEventCategory() {
        let candidates = NetworkDiscovery.candidateHostIPs()
        XCTAssertTrue(candidates.contains("192.72.1.1"))
        XCTAssertTrue(candidates.contains("192.168.1.254"))

        let eventSample = "/SD/Event/F/FILE261212-010000-000250F.TS OK 50000000 RW 2026-12-12 01:00:00"
        let parsed = AITParser.parseDirectoryResponse(eventSample)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.category, .event)

        let tsURL = URL(fileURLWithPath: "/tmp/FILE261212-000001-000224F.TS")
        XCTAssertEqual(TSRemuxer.mp4URL(for: tsURL).lastPathComponent, "FILE261212-000001-000224F.mp4")
    }
}
