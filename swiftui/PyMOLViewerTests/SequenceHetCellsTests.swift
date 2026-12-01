import XCTest
@testable import RayMol

/// Issue #938: waters show as one "O" cell in the sequence viewer, as in
/// PyMOL; ligands and ions keep the one-character-per-column spread (#201).
final class SequenceHetCellsTests: XCTestCase {

    func testWatersAreOneOCell() {
        for resn in ["HOH", "WAT", "H2O", "DOD", "D2O", "SOL", "TIP3", "hoh"] {
            XCTAssertEqual(PyMOLEngine.hetCells(resn: resn), ["O"], resn)
        }
    }

    func testLigandsAndIonsSpreadTheirName() {
        XCTAssertEqual(PyMOLEngine.hetCells(resn: "SY7"), ["S", "Y", "7"])
        XCTAssertEqual(PyMOLEngine.hetCells(resn: "EDO"), ["E", "D", "O"])
        XCTAssertEqual(PyMOLEngine.hetCells(resn: "ZN"), ["Z", "N"])
    }

    func testEmptyNameIsAPlaceholder() {
        XCTAssertEqual(PyMOLEngine.hetCells(resn: ""), ["?"])
    }

    /// End to end through the SEQPANEL parser: one water residue yields one
    /// cell, keyed to that water's chain/resi so a click selects it.
    func testParserEmitsOneCellPerWater() throws {
        let payload = """
        {"objects":[{"name":"m","residues":[
          ["A","1","ALA","2"],
          ["A","301","SY7","3","het"],
          ["A","401","HOH","4","het"],
          ["A","402","HOH","4","het"]]}],
         "colors":{"2":[1,0,0],"3":[0,1,0],"4":[0,0,1]}}
        """
        let objs = try XCTUnwrap(
            PyMOLEngine.sequenceObjects(fromPayload: Data(payload.utf8)))
        let cells = try XCTUnwrap(objs.first { $0.name == "m" })
            .residues.filter { !$0.isChainLabel && !$0.isBreak && !$0.isGap }
        XCTAssertEqual(cells.map(\.oneLetter), ["A", "S", "Y", "7", "O", "O"])
        let waters = cells.filter { $0.resn == "HOH" }
        XCTAssertEqual(waters.map(\.resi), ["401", "402"])
        XCTAssertEqual(waters.map(\.selKey), ["m/A/401", "m/A/402"])
        XCTAssertTrue(waters.allSatisfy(\.isSelectable))
    }
}
