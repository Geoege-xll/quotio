import XCTest
@testable import QuotioPlus

final class GLMQuotaFetcherTests: XCTestCase {
    func testOversizedSearchCountDoesNotDiscardValidWindows() throws {
        let data = Data("""
        {"limits":[{"type":"TIME_LIMIT","currentValue":1,"usage":1e90},
                   {"type":"TIME_LIMIT","currentValue":3,"usage":10}]}
        """.utf8)
        let quota = GLMQuotaFetcher.mapQuotaData(try JSONDecoder().decode(GLMQuotaData.self, from: data), planName: nil)
        XCTAssertEqual(quota.models.count, 1)
        XCTAssertEqual(quota.models.first?.used, 3)
        XCTAssertEqual(quota.models.first?.limit, 10)
    }

    func testMapQuotaDataAcceptsCreditLimitWindows() {
        let quota = GLMQuotaFetcher.mapQuotaData(
            GLMQuotaData(limits: [
                GLMLimit(
                    type: "CREDIT_LIMIT",
                    unit: 3,
                    number: 5,
                    percentage: 5,
                    nextResetTime: 1_786_073_946_574
                ),
                GLMLimit(
                    type: "CREDIT_LIMIT",
                    unit: 6,
                    number: 1,
                    percentage: 10,
                    nextResetTime: 1_786_660_488_998
                )
            ]),
            planName: "GLM Coding Max"
        )

        XCTAssertEqual(quota.planType, "GLM Coding Max")
        XCTAssertEqual(quota.models.map(\.name), ["zai-session", "zai-weekly"])
        XCTAssertEqual(quota.models.map(\.percentage), [95, 90])
        XCTAssertTrue(quota.models.allSatisfy { !$0.resetTime.isEmpty })
    }
}
