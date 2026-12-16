import XCTest

/// Golden values from the server (photo-edit importer.fingerprint_parts / hashlib.sha256)
/// over the pattern byte(i) = (i·7 + 3) mod 251.
final class ImportFingerprintTests: XCTestCase {
    private func pattern(_ n: Int) -> Data { Data((0..<n).map { UInt8(($0 * 7 + 3) % 251) }) }

    private let golden: [(Int, String, String)] = [
        (1000, "09070d3a4cf9c69be0fa0e12ff38ab37", "a9425c416f534025a4e2422bd14adba4ec3d4a68d10c3329be8df612964d2b6e"),
        (524_288, "3b69a27dcd04a86cecc73cc5d8e253db", "841fd8712e01a049d9f5bee1c982a3980faf5aa578e4927cd33640c4930875c7"),
        (524_289, "697257d44aa789e6c963713b4d050dea", "0bb052fbdffc086fc9602f6813f9870f10b284cc695ccc1032a8719d699dd860"),
        (3_145_745, "bb5dc36c5f76b958b2f8648d1a55642d", "b94a81035474d847a7b5f270ed72d10d51a5643254d6495dce93e2022aa22ac7"),
    ]

    func testFingerprintMatchesServer() throws {
        for (n, fp, sha) in golden {
            let d = pattern(n)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(n).bin")
            try d.write(to: url)
            XCTAssertEqual(try ImportFingerprint.of(url: url), fp, "fingerprint of \(n) bytes")
            let parts = ImportFingerprint.ranges(size: Int64(n)).map { d.subdata(in: Int($0.0)..<Int($0.0 + $0.1)) }
            XCTAssertEqual(ImportFingerprint.make(size: Int64(n), parts: parts), fp, "parts of \(n) bytes")
            XCTAssertEqual(try StreamHash.sha256(of: url), sha)
            let copy = url.appendingPathExtension("copy")
            XCTAssertEqual(try StreamHash.copy(from: url, to: copy), sha)
            XCTAssertEqual(try Data(contentsOf: copy), d)
        }
    }
}
