import XCTest
@testable import DevEcoCodeDesktop

/// The composer text view used to be capped at 160pt, and the same capped
/// value drove the enclosing `NSScrollView`. That made `documentView.height`
/// equal to `clipView.height`, so the scroll view saw nothing to scroll and
/// silently clipped everything past the sixth line — a long draft became
/// unreadable with no scrollbar. The view now grows to its content while only
/// the on-screen height is capped.
final class ComposerScrollTests: XCTestCase {

    // MARK: - Content height (text view itself)

    func testContentHeightNeverCollapsesBelowOneLine() {
        XCTAssertEqual(ComposerHeightPolicy.contentHeight(used: 0, inset: 6), 38)
        XCTAssertEqual(ComposerHeightPolicy.contentHeight(used: 10, inset: 6), 38)
    }

    func testContentHeightAddsInsetsAndRounding() {
        // used + inset*2 + 6
        XCTAssertEqual(ComposerHeightPolicy.contentHeight(used: 100, inset: 6), 118)
        // ceil() keeps a fractional layout height from clipping the last line.
        XCTAssertEqual(ComposerHeightPolicy.contentHeight(used: 100.4, inset: 6), 119)
    }

    func testContentHeightGrowsPastTheCap() {
        // The whole point: the text view keeps its full height even when the
        // composer stops growing.
        XCTAssertEqual(ComposerHeightPolicy.contentHeight(used: 582, inset: 6), 600)
        XCTAssertGreaterThan(
            ComposerHeightPolicy.contentHeight(used: 582, inset: 6),
            ComposerHeightPolicy.maxVisible
        )
    }

    // MARK: - Visible height (what SwiftUI applies)

    func testVisibleHeightIsCappedAtMax() {
        XCTAssertEqual(ComposerHeightPolicy.visibleHeight(for: 604), 160)
        XCTAssertEqual(ComposerHeightPolicy.visibleHeight(for: 160), 160)
    }

    func testVisibleHeightPassesShortContentThrough() {
        XCTAssertEqual(ComposerHeightPolicy.visibleHeight(for: 38), 38)
        XCTAssertEqual(ComposerHeightPolicy.visibleHeight(for: 118), 118)
    }

    /// The regression guard: a capped-visible draft must still leave the text
    /// view taller than the visible area, otherwise nothing scrolls.
    func testLongDraftLeavesScrollableOverflow() {
        let content = ComposerHeightPolicy.contentHeight(used: 582, inset: 6)
        let visible = ComposerHeightPolicy.visibleHeight(for: content)
        XCTAssertGreaterThan(content, visible, "text view must exceed the clip view")
        XCTAssertTrue(ComposerHeightPolicy.needsScroller(for: content))
    }

    // MARK: - Scroller visibility

    func testScrollerOnlyAppearsWhenContentOverflows() {
        XCTAssertFalse(ComposerHeightPolicy.needsScroller(for: 38))
        XCTAssertFalse(ComposerHeightPolicy.needsScroller(for: 160))
        XCTAssertTrue(ComposerHeightPolicy.needsScroller(for: 160.5))
        XCTAssertTrue(ComposerHeightPolicy.needsScroller(for: 600))
    }

    func testCapBoundaryIsNotTreatedAsOverflow() {
        // Exactly at the cap the whole draft fits, so showing a scroller would
        // be a lie (and a visible track on a composer that cannot scroll).
        let atCap = ComposerHeightPolicy.contentHeight(used: 130, inset: 6)
        XCTAssertEqual(atCap, 148)
        XCTAssertFalse(ComposerHeightPolicy.needsScroller(for: atCap))
    }

    // MARK: - Placeholder alignment

    func testPlaceholderUsesTextContainerOriginAndLineFragmentPadding() {
        let origin = ComposerHeightPolicy.placeholderOrigin(
            textContainerOrigin: CGPoint(x: 4, y: 6),
            lineFragmentPadding: 5
        )
        XCTAssertEqual(origin.x, 9)
        XCTAssertEqual(origin.y, 6)
    }
}
