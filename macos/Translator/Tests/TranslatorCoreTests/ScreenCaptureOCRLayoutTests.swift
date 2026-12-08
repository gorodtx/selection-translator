import CoreGraphics
import Testing
@testable import TranslatorCore

@Suite struct ScreenCaptureOCRLayoutTests {
    @Test func tallHeadingDoesNotJoinTwoSmallerRows() throws {
        let heading = CGRect(x: 0.04, y: 0.10, width: 0.19, height: 0.20)
        let first = CGRect(x: 0.40, y: 0.19, width: 0.16, height: 0.03)
        let second = CGRect(x: 0.40, y: 0.25, width: 0.18, height: 0.03)
        let third = CGRect(x: 0.40, y: 0.36, width: 0.10, height: 0.03)

        let rows = try ScreenCaptureOCRLayout.rows(for: [third, heading, second, first])

        #expect(rows.map { $0.sorted() } == [[1, 3], [2], [0]])
    }

    @Test func sharedBaselineKeepsDifferentFontSizesOnOneRow() throws {
        let before = CGRect(x: 0.05, y: 0.17, width: 0.05, height: 0.03)
        let large = CGRect(x: 0.05, y: 0.335, width: 0.12, height: 0.065)
        let small = CGRect(x: 0.20, y: 0.37, width: 0.17, height: 0.03)
        let after = CGRect(x: 0.05, y: 0.45, width: 0.08, height: 0.03)

        let rows = try ScreenCaptureOCRLayout.rows(for: [large, before, small, after, .zero])

        #expect(rows.map { $0.sorted() } == [[1], [0, 2], [3]])
    }

    @Test func tallHeadingDoesNotMoveToALaterBaseline() throws {
        let heading = CGRect(x: 0.04, y: 0.10, width: 0.19, height: 0.20)
        let first = CGRect(x: 0.40, y: 0.15, width: 0.16, height: 0.03)
        let second = CGRect(x: 0.40, y: 0.27, width: 0.18, height: 0.03)

        #expect(try ScreenCaptureOCRLayout.rows(for: [second, first, heading]) == [[2], [1], [0]])
    }

    @Test func cancellationStopsRowGrouping() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ScreenCaptureOCRLayout.rows(for: [])
        }

        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
