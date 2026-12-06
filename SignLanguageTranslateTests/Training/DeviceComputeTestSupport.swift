import XCTest
@testable import SignLanguageTranslate

/// Stop is cooperative. Tests must let their stopped operation return before
/// another test starts using the process-wide device reservation.
@MainActor
func waitForDeviceComputeTeardown() async throws {
    let end = ContinuousClock.now.advanced(by: .seconds(2))
    while DeviceComputeLease.shared.isBusy(), ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertFalse(DeviceComputeLease.shared.isBusy(), "Test left device computation active after teardown")
}
