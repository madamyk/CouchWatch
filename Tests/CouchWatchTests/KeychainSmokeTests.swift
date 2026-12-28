import XCTest
@testable import CouchWatchApp

final class KeychainSmokeTests: XCTestCase {
    func testTemporaryItem() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DOGCAM_TEST_KEYCHAIN"] == "1",
                          "Set DOGCAM_TEST_KEYCHAIN=1 to test a temporary Keychain item.")
        let vault = PairingKeychain(service:"local.dogcam.tests." + UUID().uuidString)
        let value = SavedPairing(id:UUID(),host:"mac.home.ts.net", login:"test@example.org", verifier:Data(repeating:0,count:32))
        try vault.write(value)
        defer { try? vault.write(nil) }
        XCTAssertEqual(try vault.read(),value)
        let next = SavedPairing(id:UUID(),host:value.host,login:value.login,verifier:Data(repeating:1,count:32))
        try vault.write(next)
        XCTAssertEqual(try vault.read(),next)
        try vault.write(nil)
        XCTAssertNil(try vault.read())
    }
}
