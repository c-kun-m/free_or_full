import XCTest
@testable import PhoneAssistant

final class PairingTests: XCTestCase {
    func testOnlyCompleteDesktopTriplesAreAccepted() throws {
        let pin = String(repeating: "A9", count: 32)
        let code = String(repeating: "5f", count: 16)
        let address = "https://192.168.10.2:4319"
        let block = "Pairing code (one use, 5 minutes): \(code)\r\nTLS certificate SHA-256: \(pin)\r\nAddress: \(address)"
        let value = try XCTUnwrap(DesktopPairing(block))
        XCTAssertEqual(value.address, address)
        XCTAssertEqual(value.fingerprint, pin.lowercased())
        XCTAssertEqual(value.code, code)
        for bad in ["http://192.168.10.2:4319", "https://tester@host:443", "https://host:443/redirect",
                    "https://host:443?query=1", "https://host:65536", "https://host:0"] {
            XCTAssertNil(DesktopPairing(block.replacingOccurrences(of: address, with: bad)))
        }
        XCTAssertNil(DesktopPairing(block.replacingOccurrences(of: code, with: "missing")))
        XCTAssertNil(DesktopPairing(block.replacingOccurrences(of: pin, with: code)))
        XCTAssertNil(DesktopPairing(block + "\nAddress: https://second:443"))
        XCTAssertNil(DesktopPairing(block + String(repeating: "\n", count: 4096)))
    }

    @MainActor func testPairingDoesNotFollowRedirects() async throws {
        let delegate = PinnedTrust(fingerprint: String(repeating: "a", count: 64), host: "localhost")
        let start = try XCTUnwrap(URL(string: "https://localhost:4319/v1/pairings/claim"))
        let target = try XCTUnwrap(URL(string: "https://other.invalid:4319/v1/pairings/claim"))
        let response = try XCTUnwrap(HTTPURLResponse(url: start, statusCode: 307, httpVersion: "HTTP/1.1",
                                                     headerFields: ["Location": target.absoluteString]))
        let task = URLSession.shared.dataTask(with: start)
        defer { task.cancel() }
        let redirect: URLRequest? = await withCheckedContinuation { finish in
            delegate.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                                newRequest: URLRequest(url: target)) { finish.resume(returning: $0) }
        }
        XCTAssertNil(redirect)
    }
}
