import Foundation
import XCTest
@testable import NovaPDF

final class KeychainTests: XCTestCase {
    func testEndpointCredentialLifecycle() throws {
        let base = "https://" + UUID().uuidString.lowercased() + ".invalid"
        let first = UUID().uuidString
        let second = UUID().uuidString
        XCTAssertTrue(try KeychainManager.read(base: base).isEmpty)
        try KeychainManager.save(first, base: base)
        defer { try? KeychainManager.save("", base: base) }
        XCTAssertTrue(try KeychainManager.read(base: base + "/") == first)
        try KeychainManager.save(second, base: base)
        XCTAssertTrue(try KeychainManager.read(base: base) == second)
        try KeychainManager.save("", base: base)
        XCTAssertTrue(try KeychainManager.read(base: base).isEmpty)
    }
}
