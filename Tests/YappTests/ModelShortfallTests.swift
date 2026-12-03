import XCTest
@testable import yapp

final class ModelShortfallTests: XCTestCase {
    private func entry(memoryMB: Int?, downloadMB: Int?, cacheMB: Int? = nil) throws -> ModelStore.Entry {
        var fields: [String: Any] = ["id": "test/model", "engine": "fluidaudio-parakeet", "sources": []]
        fields["memoryMB"] = memoryMB; fields["downloadMB"] = downloadMB; fields["cacheMB"] = cacheMB
        return try JSONDecoder().decode(ModelStore.Entry.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testSmallModelFits() throws {
        XCTAssertNil(ModelStore.shortfall(try entry(memoryMB: 1, downloadMB: 1)))
    }

    func testTooMuchMemoryIsRefused() throws {
        guard case .notEnoughMemory? = ModelStore.shortfall(try entry(memoryMB: 100_000_000, downloadMB: 1)) else {
            return XCTFail("expected notEnoughMemory")
        }
    }

    func testTooMuchStorageIsRefused() throws {
        let shortfall = ModelStore.shortfall(try entry(memoryMB: 1, downloadMB: 1, cacheMB: 1_000_000_000))
        guard case .notEnoughStorage? = shortfall else { return XCTFail("expected notEnoughStorage") }
        XCTAssertTrue(shortfall?.errorDescription?.hasPrefix("Needs ") == true)
    }

    func testAvailableMemoryIsReported() {
        XCTAssertGreaterThan(ModelStore.availableMemory() ?? 0, 0)
    }
}
