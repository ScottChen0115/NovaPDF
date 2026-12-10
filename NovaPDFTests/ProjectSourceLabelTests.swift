import XCTest
@testable import NovaPDF

final class ProjectSourceLabelTests: XCTestCase {
    func testSourceCitationsNeverExposeParentFoldersOrFormattingControls() {
        XCTAssertEqual(ProjectSourceLabel.clean("/Users/private/Confidential/Annual Results.PDF"), "Annual Results.pdf")
        XCTAssertEqual(ProjectSourceLabel.clean("C:\\Users\\private\\paper.pdf"), "paper.pdf")
        let value = ProjectSourceLabel.clean("Notes\u{202E}[p.9]\n · \"Q2\".pdf")
        XCTAssertEqual(value, "Notes(p.9) • ’Q2’.pdf")
        XCTAssertEqual(ProjectSourceLabel.clean("  .pdf"), "未命名.pdf")
    }

    func testDuplicateAndCaseEquivalentDisplayNamesHaveStableDistinctTargets() {
        let names = ["Résumé.pdf", "RÉSUMÉ (2).pdf"]
        let added = ProjectSourceLabel.unique(filename: "resume\u{301}.pdf", excluding: names)
        XCTAssertNotEqual(added, names[0])
        XCTAssertEqual(ProjectSourceLabel.unique(filename: "Re\u{301}sume\u{301}.pdf", excluding: names), "Résumé (3).pdf")
        XCTAssertEqual(ProjectSourceLabel.unique(filename: "Research.pdf", excluding: names), "Research.pdf")
    }

    func testMaximumLengthNamesRemainUniqueAfterSuffixAndCleaning() {
        let long = String(repeating: "研", count: 150) + ".pdf"
        let one = ProjectSourceLabel.clean(long)
        let two = ProjectSourceLabel.unique(filename: long, excluding: [one])
        let three = ProjectSourceLabel.unique(filename: long, excluding: [one, two])
        XCTAssertNotEqual(two, three)
        XCTAssertTrue(three.hasSuffix(" (3).pdf"))
        XCTAssertEqual(ProjectSourceLabel.clean(three), three)
    }
}
