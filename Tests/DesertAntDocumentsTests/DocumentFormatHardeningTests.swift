import Foundation
import XCTest
@testable import DesertAntDocuments

/// Verifies document-engine hardening fixes across XMLMini, Word (DOCX/ODT),
/// Spreadsheet (XLSX shared formulas / ODS), and Slides (PPTX tables, bounds, notes, orphan cleanup).
final class DocumentFormatHardeningTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-doc-hardening-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testXMLMiniRejectsTruncatedUnclosedTags() {
        XCTAssertThrowsError(try XMLMini.parse("<root><child>incomplete")) { err in
            XCTAssertTrue(err.localizedDescription.contains("unclosed"))
        }
    }

    func testWordSplitRunsNBSPTrackedTableCellAndSearchExcludesDeleted() throws {
        let dir = try makeTempDir("word-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }
        let docxURL = dir.appendingPathComponent("contract.docx")

        // Craft a DOCX with <w:lastRenderedPageBreak/>, NBSP, smart quote, and a multi-paragraph table cell.
        var archive = try OOXMLArchive(data: WordExtension.minimalDOCXData(title: "Master Agreement"))
        archive.setUTF8("word/document.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p>
              <w:r><w:t xml:space="preserve">The vendor’s </w:t></w:r>
              <w:r><w:lastRenderedPageBreak/><w:t xml:space="preserve">thirty\u{00A0}days</w:t></w:r>
              <w:r><w:t xml:space="preserve"> notice applies.</w:t></w:r>
            </w:p>
            <w:tbl>
              <w:tr>
                <w:tc><w:tcPr><w:tcW w:w="4000" w:type="dxa"/></w:tcPr><w:p><w:r><w:t>Item</w:t></w:r></w:p></w:tc>
                <w:tc><w:tcPr><w:tcW w:w="4000" w:type="dxa"/></w:tcPr><w:p><w:r><w:t>Old Line 1</w:t></w:r></w:p><w:p><w:r><w:t>Old Line 2</w:t></w:r></w:p></w:tc>
              </w:tr>
            </w:tbl>
            <w:sectPr/>
          </w:body>
        </w:document>
        """)
        try archive.serialize().write(to: docxURL)

        let word = WordExtension()
        let plan = try word.planEdit(
            at: docxURL,
            operations: [
                // Matches across <w:lastRenderedPageBreak/> + smart apostrophe + NBSP using snake_case track_changes!
                DocumentOperation(op: "replace_text", params: [
                    "old": .string("vendor's thirty days"),
                    "new": .string("vendor's sixty days"),
                    "track_changes": .bool(true),
                ]),
                // Updates multi-paragraph cell with track_changes and removes stale second paragraph!
                DocumentOperation(op: "set_table_cell", params: [
                    "table": .int(1),
                    "row": .int(1),
                    "col": .int(2),
                    "text": .string("New Value"),
                    "track_changes": .bool(true),
                ]),
                // Appends a row preserving <w:tcPr>
                DocumentOperation(op: "append_table_row", params: [
                    "table": .int(1),
                    "cells": .array([.string("Row 2"), .string("42")]),
                ]),
                // Adds a new table with tblPr and tblGrid
                DocumentOperation(op: "add_table", params: [
                    "rows": .array([
                        .array([.string("Lang"), .string("Status")]),
                        .array([.string("Deutsch"), .string("OK")]),
                    ]),
                ]),
            ],
            options: DocumentEditOptions(trackChanges: false, author: "LegalBot")
        )
        try plan.proposedBytes.write(to: docxURL)

        // Validate clean XML
        XCTAssertTrue(word.validate(at: docxURL).isEmpty)

        // Read WITH tracked changes: shows del + ins
        let trackedRead = try word.read(at: docxURL, request: DocumentReadRequest(includeTrackedChanges: true))
        XCTAssertTrue(trackedRead.text.contains("sixty days"))
        XCTAssertTrue(trackedRead.text.contains("{+New Value+}"))
        XCTAssertFalse(trackedRead.text.contains("Old Line 2\n")) // stale 2nd <w:p> removed

        // Search MUST exclude deleted tracked text ("thirty days" / "Old Line 1")
        let deletedHits = try word.search(at: docxURL, query: DocumentSearchQuery(query: "thirty"))
        XCTAssertTrue(deletedHits.isEmpty, "Search must not match deleted tracked text")
        let activeHits = try word.search(at: docxURL, query: DocumentSearchQuery(query: "sixty days"))
        XCTAssertEqual(activeHits.count, 1)

        // Check XML structure for tblPr/tblGrid and cloned tcPr
        let outArchive = try OOXMLArchive(data: plan.proposedBytes)
        let outXML = try outArchive.readUTF8("word/document.xml")
        XCTAssertTrue(outXML.contains("<w:tblGrid>"))
        XCTAssertTrue(outXML.contains("<w:tblBorders>"))
        // Cloned tcPr width 4000 appears at least 4 times (2 in row 1 + 2 in appended row 2)
        XCTAssertGreaterThanOrEqual(outXML.components(separatedBy: "w:w=\"4000\"").count - 1, 4)
    }

    func testXLSXSharedFormulaFollowersRecalculateAndValidateCatchesCorruptXML() throws {
        let dir = try makeTempDir("xlsx-shared")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xlsxURL = dir.appendingPathComponent("shared.xlsx")

        var archive = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sales"))
        archive.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1"><c r="A1" t="inlineStr"><is><t>Qty</t></is></c><c r="B1" t="inlineStr"><is><t>Price</t></is></c><c r="C1" t="inlineStr"><is><t>Total</t></is></c></row>
            <row r="2"><c r="A2"><v>2</v></c><c r="B2"><v>10</v></c><c r="C2"><f t="shared" ref="C2:C3" si="0">A2*B2</f><v>20</v></c></row>
            <row r="3"><c r="A3"><v>5</v></c><c r="B3"><v>10</v></c><c r="C3"><f t="shared" si="0"/><v>50</v></c></row>
            <row r="4"><c r="A4" t="inlineStr"><is><t>Grand</t></is></c><c r="C4"><f>SUM(C2:C3)</f><v>70</v></c></row>
          </sheetData>
        </worksheet>
        """)
        try archive.serialize().write(to: xlsxURL)

        let xl = SpreadsheetExtension()
        let plan = try xl.planEdit(
            at: xlsxURL,
            operations: [
                DocumentOperation(op: "set_cells", params: [
                    "sheet": .string("Sales"),
                    "cells": .object(["A3": .int(8)]),
                ]),
            ],
            options: DocumentEditOptions()
        )
        try plan.proposedBytes.write(to: xlsxURL)

        let readRes = try xl.read(at: xlsxURL, request: DocumentReadRequest(section: "Sales"))
        XCTAssertTrue(readRes.text.contains("80"), "Shared follower C3 must recalculate 8*10=80: \(readRes.text)")
        XCTAssertTrue(readRes.text.contains("100"), "Grand total C4 must recalculate 20+80=100: \(readRes.text)")
        XCTAssertTrue(xl.validate(at: xlsxURL).isEmpty)

        // Corrupt worksheet XML MUST be caught by validate!
        var badArchive = try OOXMLArchive(data: plan.proposedBytes)
        badArchive.setUTF8("xl/worksheets/sheet1.xml", text: "<worksheet><sheetData><row r=\"1\">")
        let badURL = dir.appendingPathComponent("corrupt.xlsx")
        try badArchive.serialize().write(to: badURL)
        XCTAssertFalse(xl.validate(at: badURL).isEmpty)
    }

    func testSlidesBoundsAddTableMultilineNotesAndDeleteSlideCleansOrphanNotes() throws {
        let dir = try makeTempDir("pptx-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pptxURL = dir.appendingPathComponent("deck.pptx")

        let slides = SlidesExtension()
        let createPlan = try slides.create(
            at: pptxURL,
            spec: DocumentCreateSpec(
                title: "Q4 Review",
                operations: [
                    DocumentOperation(op: "add_slide", params: [
                        "title": .string("Regional Revenue"),
                        "bullets": .array([.string("EMEA up 24%")]),
                    ]),
                    DocumentOperation(op: "add_table", params: [
                        "slide": .int(2),
                        "rows": .array([
                            .array([.string("Region"), .string("EUR")]),
                            .array([.string("DACH"), .string("1.4M")]),
                        ]),
                    ]),
                    DocumentOperation(op: "set_notes", params: [
                        "slide": .int(2),
                        "text": .string("Line 1 talking point\nLine 2 source citation"),
                    ]),
                ]
            )
        )
        try createPlan.proposedBytes.write(to: pptxURL)
        XCTAssertTrue(slides.validate(at: pptxURL).isEmpty)

        let archive = try OOXMLArchive(data: createPlan.proposedBytes)
        let presXML = try archive.readUTF8("ppt/presentation.xml")
        XCTAssertTrue(presXML.contains("p:sldSz"))
        let slide2XML = try archive.readUTF8("ppt/slides/slide2.xml")
        XCTAssertTrue(slide2XML.contains("a:xfrm"))
        XCTAssertTrue(slide2XML.contains("<a:tbl>"))
        let notesXML = try archive.readUTF8("ppt/notesSlides/notesSlide1.xml")
        XCTAssertEqual(notesXML.components(separatedBy: "<a:p>").count - 1, 2)

        let readRes = try slides.read(at: pptxURL, request: DocumentReadRequest())
        XCTAssertTrue(readRes.text.contains("DACH"))
        XCTAssertTrue(readRes.text.contains("Line 2 source citation"))

        // Delete slide 2 -> orphan notesSlide1.xml MUST also be removed!
        let delPlan = try slides.planEdit(
            at: pptxURL,
            operations: [DocumentOperation(op: "delete_slide", params: ["slide": .int(2)])],
            options: DocumentEditOptions()
        )
        let afterArchive = try OOXMLArchive(data: delPlan.proposedBytes)
        XCTAssertFalse(afterArchive.contains("ppt/notesSlides/notesSlide1.xml"))
    }

    func testODTHeaderRowsODSValueFallbackAndValidation() throws {
        let dir = try makeTempDir("odf-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        // ODT with table-header-rows + repeated columns
        var odtArch = OOXMLArchive()
        odtArch.setUTF8("content.xml", text: """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0">
          <office:body><office:text>
            <text:h text:outline-level="1">Rapport</text:h>
            <table:table>
              <table:table-header-rows>
                <table:table-row>
                  <table:table-cell><text:p>Pays</text:p></table:table-cell>
                  <table:table-cell><text:p>TVA</text:p></table:table-cell>
                </table:table-row>
              </table:table-header-rows>
              <table:table-row>
                <table:table-cell><text:p>France</text:p></table:table-cell>
                <table:table-cell><text:p>20%</text:p></table:table-cell>
              </table:table-row>
            </table:table>
          </office:text></office:body>
        </office:document-content>
        """)
        let odtURL = dir.appendingPathComponent("rapport.odt")
        try odtArch.serialize().write(to: odtURL)
        let word = WordExtension()
        let odtRead = try word.read(at: odtURL, request: DocumentReadRequest())
        XCTAssertTrue(odtRead.text.contains("Pays"))
        XCTAssertTrue(odtRead.text.contains("France"))
        XCTAssertTrue(word.validate(at: odtURL).isEmpty)

        // Corrupt ODT fails validation
        let badOdt = dir.appendingPathComponent("bad.odt")
        try Data("not a zip".utf8).write(to: badOdt)
        XCTAssertFalse(word.validate(at: badOdt).isEmpty)

        // ODS with office:value fallback (empty <text:p>) and table-header-rows
        var odsArch = OOXMLArchive()
        odsArch.setUTF8("content.xml", text: """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0">
          <office:body><office:spreadsheet>
            <table:table table:name="Faktury">
              <table:table-header-rows>
                <table:table-row>
                  <table:table-cell><text:p>Kod</text:p></table:table-cell>
                  <table:table-cell><text:p>Kwota</text:p></table:table-cell>
                </table:table-row>
              </table:table-header-rows>
              <table:table-row>
                <table:table-cell><text:p>Hello,<text:s/>Calc!</text:p></table:table-cell>
                <table:table-cell office:value-type="float" office:value="1250.5"/>
              </table:table-row>
            </table:table>
          </office:spreadsheet></office:body>
        </office:document-content>
        """)
        let odsURL = dir.appendingPathComponent("faktury.ods")
        try odsArch.serialize().write(to: odsURL)
        let xl = SpreadsheetExtension()
        let odsRead = try xl.read(at: odsURL, request: DocumentReadRequest())
        XCTAssertTrue(odsRead.text.contains("Kod"))
        XCTAssertTrue(odsRead.text.contains("Hello, Calc!"), "ODF <text:s/> space must be preserved: \(odsRead.text)")
        XCTAssertTrue(odsRead.text.contains("1250.5"))
        XCTAssertTrue(xl.validate(at: odsURL).isEmpty)

        let badOds = dir.appendingPathComponent("bad.ods")
        try Data("not a zip".utf8).write(to: badOds)
        XCTAssertFalse(xl.validate(at: badOds).isEmpty)
    }

    func testXLSXValidateSkipsStructuredTableRefsAndRespectsEvaluateFormulasFlag() throws {
        let dir = try makeTempDir("xlsx-structured-refs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xlsxURL = dir.appendingPathComponent("payroll.xlsx")

        var archive = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "NOMINA"))
        archive.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1"><c r="A1" t="inlineStr"><is><t>Val</t></is></c><c r="B1" t="inlineStr"><is><t>Rate</t></is></c><c r="C1" t="inlineStr"><is><t>DivZero</t></is></c></row>
            <row r="2">
              <c r="A2"><v>10</v></c>
              <c r="B2"><f>(VLOOKUP(tblNomina[[#This Row],[WORKER]],tblEmpleados[[NOMBRE]:[DEDUCCIONES]],3,FALSE))/7</f><v>1071.43</v></c>
              <c r="C2"><f>1/0</f></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        try archive.serialize().write(to: xlsxURL)

        let xl = SpreadsheetExtension()
        // With evaluateFormulas: true, structured table ref B2 must NOT emit a false #VALUE!,
        // while genuine division-by-zero C2 MUST still be caught.
        let issuesWithEval = xl.validate(at: xlsxURL, evaluateFormulas: true)
        XCTAssertFalse(issuesWithEval.contains { $0.location == "NOMINA!B2" }, "Structured table ref must not trigger false error: \(issuesWithEval)")
        XCTAssertTrue(issuesWithEval.contains { $0.location == "NOMINA!C2" && $0.code == "formula_eval_error" })

        // With evaluateFormulas: false (when LibreOffice is authoritative), formula evaluation is skipped.
        let issuesNoEval = xl.validate(at: xlsxURL, evaluateFormulas: false)
        XCTAssertTrue(issuesNoEval.isEmpty)

        // Static non-formula #N/A dataset cells must NOT be flagged as formula errors.
        var naArchive = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        naArchive.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="2"><c r="C2" t="e"><v>#N/A</v></c></row>
          </sheetData>
        </worksheet>
        """)
        let naURL = dir.appendingPathComponent("na-rows.xlsx")
        try naArchive.serialize().write(to: naURL)
        XCTAssertTrue(xl.validate(at: naURL, evaluateFormulas: true).isEmpty)
    }

    func testWordReplaceTextMatchesAcrossConsecutiveParagraphsWithTrackChanges() throws {
        let dir = try makeTempDir("word-multiparagraph")
        defer { try? FileManager.default.removeItem(at: dir) }
        let docxURL = dir.appendingPathComponent("clauses.docx")

        var archive = try OOXMLArchive(data: WordExtension.minimalDOCXData(title: "Clauses"))
        archive.setUTF8("word/document.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>[choose relevant option: OPTION 1: Article 28(3)</w:t></w:r></w:p>
            <w:p><w:r><w:t>OPTION 2: Article 29(3) of Regulation (EU) 2018/1725]</w:t></w:r></w:p>
            <w:sectPr/>
          </w:body>
        </w:document>
        """)
        try archive.serialize().write(to: docxURL)

        let word = WordExtension()
        let plan = try word.planEdit(
            at: docxURL,
            operations: [
                DocumentOperation(op: "replace_text", params: [
                    "old": .string("[choose relevant option: OPTION 1: Article 28(3) OPTION 2: Article 29(3) of Regulation (EU) 2018/1725]"),
                    "new": .string("Article 28(3) of Regulation (EU) 2016/679"),
                    "track_changes": .bool(true),
                    "author": .string("EU Legal Review"),
                ]),
            ],
            options: DocumentEditOptions(trackChanges: false, author: "Default")
        )
        let outArchive = try OOXMLArchive(data: plan.proposedBytes)
        let outXML = try outArchive.readUTF8("word/document.xml")
        XCTAssertTrue(outXML.contains("<w:del "), "Tracked multi-paragraph replacement must emit <w:del>")
        XCTAssertTrue(outXML.contains("<w:ins "), "Tracked multi-paragraph replacement must emit <w:ins>")
        XCTAssertTrue(outXML.contains("Article 28(3) of Regulation (EU) 2016/679"))
        // Both original paragraphs should remain represented inside <w:del> so Reject restores them cleanly.
        XCTAssertTrue(outXML.contains("OPTION 1: Article 28(3)"))
        XCTAssertTrue(outXML.contains("OPTION 2: Article 29(3) of Regulation (EU) 2018/1725]"))
    }

    func testWordMultiParagraphReplaceIsolatesTableCellsAndTablesAndSupportsReplaceAllAndHint() throws {
        let dir = try makeTempDir("word-multiparagraph-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }
        let docxURL = dir.appendingPathComponent("table-isolation.docx")

        var archive = try OOXMLArchive(data: WordExtension.minimalDOCXData(title: "Isolation"))
        archive.setUTF8("word/document.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>Before table text</w:t></w:r></w:p>
            <w:tbl>
              <w:tr>
                <w:tc><w:p><w:r><w:t>CellAlpha</w:t></w:r></w:p></w:tc>
                <w:tc><w:p><w:r><w:t>CellBeta</w:t></w:r></w:p></w:tc>
              </w:tr>
            </w:tbl>
            <w:p><w:r><w:t>After table text</w:t></w:r></w:p>
            <w:p><w:r><w:t>Prefix: First line</w:t></w:r></w:p>
            <w:p><w:r><w:t>Second line :Suffix</w:t></w:r></w:p>
            <w:p><w:r><w:t>Prefix: First line</w:t></w:r></w:p>
            <w:p><w:r><w:t>Second line :Suffix</w:t></w:r></w:p>
            <w:sectPr/>
          </w:body>
        </w:document>
        """)
        try archive.serialize().write(to: docxURL)

        let word = WordExtension()

        // Must NOT match across separate table cells.
        XCTAssertThrowsError(try word.planEdit(
            at: docxURL,
            operations: [
                DocumentOperation(op: "replace_text", params: [
                    "old": .string("CellAlpha CellBeta"),
                    "new": .string("MERGED"),
                ]),
            ],
            options: DocumentEditOptions(trackChanges: false, author: "Test")
        ))

        // Must NOT jump across a <w:tbl> separating two body paragraphs.
        XCTAssertThrowsError(try word.planEdit(
            at: docxURL,
            operations: [
                DocumentOperation(op: "replace_text", params: [
                    "old": .string("Before table text After table text"),
                    "new": .string("JUMPED"),
                ]),
            ],
            options: DocumentEditOptions(trackChanges: false, author: "Test")
        ))

        // Near-miss error should include closest paragraph hint.
        do {
            _ = try word.planEdit(
                at: docxURL,
                operations: [
                    DocumentOperation(op: "replace_text", params: [
                        "old": .string("Before table text WITH TYPO"),
                        "new": .string("X"),
                    ]),
                ],
                options: DocumentEditOptions(trackChanges: false, author: "Test")
            )
            XCTFail("Expected near-miss replace_text to throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Closest paragraph text"), "Expected closest paragraph hint: \(error)")
        }

        // Plain (tracked: false) replaceAll: true across 2 sibling multi-paragraph spans must update both and preserve prefix/suffix.
        let plainPlan = try word.planEdit(
            at: docxURL,
            operations: [
                DocumentOperation(op: "replace_text", params: [
                    "old": .string("First line Second line"),
                    "new": .string("Combined"),
                    "all": .bool(true),
                    "track_changes": .bool(false),
                ]),
            ],
            options: DocumentEditOptions(trackChanges: false, author: "Test")
        )
        let plainXML = try OOXMLArchive(data: plainPlan.proposedBytes).readUTF8("word/document.xml")
        XCTAssertEqual(plainXML.components(separatedBy: "Prefix: Combined :Suffix").count - 1, 2)
    }

    func testXLSXUnsupportedFormulaSyntaxRespectsStringLiterals() throws {
        let dir = try makeTempDir("xlsx-syntax-literals")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xlsxURL = dir.appendingPathComponent("syntax.xlsx")

        var archive = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        archive.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1" t="inlineStr"><is><t>@</t></is></c>
              <c r="B1"><f>_xlfn.XLOOKUP(A1,A1:A1,A1:A1)</f><v>@</v></c>
              <c r="C1"><f>IF(A1="@",1/0,2)</f></c>
              <c r="D1"><f>[External.xlsx]Sheet1!A1+1</f><v>2</v></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        try archive.serialize().write(to: xlsxURL)

        let xl = SpreadsheetExtension()
        let issues = xl.validate(at: xlsxURL, evaluateFormulas: true)
        XCTAssertFalse(issues.contains { $0.location == "Sheet1!B1" }, "_xlfn formula must be skipped")
        XCTAssertFalse(issues.contains { $0.location == "Sheet1!D1" }, "External workbook ref must be skipped")
        XCTAssertTrue(issues.contains { $0.location == "Sheet1!C1" && $0.code == "formula_eval_error" }, "Quoted @ in IF must still evaluate and catch 1/0: \(issues)")
    }

    func testPDFFillFormReportsRemainingUnfilledTextFields() throws {
        // Minimal valid PDF 1.4 with two AcroForm text fields ("FirstName" and "LastName").
        let objects: [String] = [
            "1 0 obj\n<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] >> >>\nendobj\n",
            "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
            "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>\nendobj\n",
            "4 0 obj\n<< /Type /Annot /Subtype /Widget /FT /Tx /T (FirstName) /V () /Rect [50 700 200 720] /P 3 0 R >>\nendobj\n",
            "5 0 obj\n<< /Type /Annot /Subtype /Widget /FT /Tx /T (LastName) /V () /Rect [50 660 200 680] /P 3 0 R >>\nendobj\n",
        ]
        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = []
        for obj in objects {
            offsets.append(pdf.utf8.count)
            pdf.append(obj)
        }
        let xrefPos = pdf.utf8.count
        pdf.append("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n")
        for off in offsets {
            pdf.append(String(format: "%010d 00000 n \n", off))
        }
        pdf.append("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xrefPos)\n%%EOF\n")

        let dir = try makeTempDir("pdf-fill-summary")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pdfURL = dir.appendingPathComponent("form.pdf")
        let origData = Data(pdf.utf8)
        try origData.write(to: pdfURL)

        let ext = PDFExtension()
        // Test cross-platform path directly
        let crossPlan = try ext.planEditCrossPlatform(
            at: pdfURL,
            beforeData: origData,
            operations: [
                DocumentOperation(op: "fill_form", params: ["fields": .object(["FirstName": .string("Ada")])])
            ],
            options: DocumentEditOptions()
        )
        XCTAssertTrue(crossPlan.summary.contains("Remaining unfilled text fields (1)"), "Cross-platform summary should report 1 remaining field: \(crossPlan.summary)")
        XCTAssertTrue(crossPlan.summary.contains("LastName"), "Cross-platform summary should name LastName: \(crossPlan.summary)")
        XCTAssertFalse(crossPlan.summary.contains("FirstName"), "Filled field FirstName should not be listed as unfilled: \(crossPlan.summary)")

        // Test platform default planEdit (PDFKit on macOS, PurePDFEditor on Linux/Windows)
        let nativePlan = try ext.planEdit(
            at: pdfURL,
            operations: [
                DocumentOperation(op: "fill_form", params: ["fields": .object(["FirstName": .string("Ada")])])
            ],
            options: DocumentEditOptions()
        )
        XCTAssertTrue(nativePlan.summary.contains("Remaining unfilled text fields (1)"), "Native summary should report 1 remaining field: \(nativePlan.summary)")
        XCTAssertTrue(nativePlan.summary.contains("LastName"), "Native summary should name LastName: \(nativePlan.summary)")

        // Zero matched keys must fail with available AcroForm field names listed.
        XCTAssertThrowsError(try ext.planEditCrossPlatform(
            at: pdfURL,
            beforeData: origData,
            operations: [
                DocumentOperation(op: "fill_form", params: ["fields": .object(["Wrong Key": .string("Ada")])])
            ],
            options: DocumentEditOptions()
        )) { err in
            let msg = "\(err)"
            XCTAssertTrue(msg.contains("FirstName") && msg.contains("LastName"), "Error should list available fields: \(msg)")
        }
        XCTAssertThrowsError(try ext.planEdit(
            at: pdfURL,
            operations: [
                DocumentOperation(op: "fill_form", params: ["fields": .object(["Wrong Key": .string("Ada")])])
            ],
            options: DocumentEditOptions()
        )) { err in
            let msg = "\(err)"
            XCTAssertTrue(msg.contains("FirstName") && msg.contains("LastName"), "Native error should list available fields: \(msg)")
        }
    }

    func testPDFLigatureNormalizationAndFullDocumentSearchOverflow() throws {
        XCTAssertEqual(PDFExtension.normalizeExtractedText("Codice \u{FB01}scale and \u{FB02}ow o\u{FB00}set \u{FB03}ce"), "Codice fiscale and flow offset ffice")

        var pages: [String] = []
        for p in 1...135 {
            if p <= 45 {
                pages.append("Recital \(p): as referred to in ANNEX III of this Regulation.")
            } else if p == 127 {
                pages.append("ANNEX III\nHigh-risk AI systems referred to in Article 6(2)")
            } else if p == 130 {
                pages.append("ANNEX IV\nTechnical documentation (see ANNEX III)")
            } else {
                pages.append("Page \(p) body text.")
            }
        }
        let hits = try PDFExtension.searchNormalizedPages(
            pages,
            query: DocumentSearchQuery(query: "ANNEX III", caseSensitive: false, isRegex: false, maxMatches: 20)
        )
        XCTAssertLessThanOrEqual(hits.count, 20)
        XCTAssertEqual(hits.first?.location, "Page 127", "Heading hit on Page 127 must surface FIRST despite 45 earlier mentions: \(hits.map(\.location))")
        let summaryHit = hits.first { $0.section == "Search summary" }
        XCTAssertNotNil(summaryHit, "Summary hit should be present near the top: \(hits.map(\.section))")
        XCTAssertTrue(summaryHit?.snippet.contains("130") == true, "Summary should cite latest matching page 130: \(summaryHit?.snippet ?? "")")
    }

    func testSlidesReplaceTextStripsMarkdownHeadingPrefixAndGivesHint() throws {
        let dir = try makeTempDir("pptx-md-prefix")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pptxURL = dir.appendingPathComponent("deck.pptx")

        let slides = SlidesExtension()
        let created = try slides.create(
            at: pptxURL,
            spec: DocumentCreateSpec(title: "Title of the first slide", operations: [], options: DocumentEditOptions())
        )
        try created.proposedBytes.write(to: pptxURL)

        let plan = try slides.planEdit(
            at: pptxURL,
            operations: [
                DocumentOperation(op: "replace_text", params: [
                    "old": .string("# Title of the first slide"),
                    "new": .string("# European Economic Outlook 2024"),
                ])
            ],
            options: DocumentEditOptions()
        )
        try plan.proposedBytes.write(to: pptxURL)
        let readAfter = try slides.read(at: pptxURL, request: DocumentReadRequest())
        XCTAssertTrue(readAfter.text.contains("European Economic Outlook 2024"), "Replaced title should appear: \(readAfter.text)")
        XCTAssertFalse(readAfter.text.contains("## European"), "Leading '# ' from replacement should not be duplicated: \(readAfter.text)")
    }

    func testFormulaEvaluatorFindMidSumproductCountifsAndErrorPropagation() throws {
        let cells: [CellCoordinate: FormulaValue] = [
            CellCoordinate(col: 1, row: 1): .string("PO 99171 Dell Vostro - Mark"),
            CellCoordinate(col: 2, row: 1): .number(10),
            CellCoordinate(col: 2, row: 2): .number(20),
            CellCoordinate(col: 3, row: 1): .number(3),
            CellCoordinate(col: 3, row: 2): .number(4),
            CellCoordinate(col: 4, row: 1): .string("Open"),
            CellCoordinate(col: 4, row: 2): .string("Closed"),
            CellCoordinate(col: 5, row: 1): .number(2024),
            CellCoordinate(col: 5, row: 2): .number(2024),
        ]
        let eval = FormulaEvaluator(defaultSheet: "Sheet1") { _, coord in
            cells[coord] ?? .empty
        }
        // MID + FIND 3-arg extraction (exact pattern from real spreadsheet tasks)
        let extracted = eval.evaluate("=MID(A1, FIND(\" \", A1, FIND(\" \", A1)+1)+1, FIND(\"-\", A1)-FIND(\" \", A1, FIND(\" \", A1)+1)-1)")
        XCTAssertEqual(extracted, .string("Dell Vostro "))

        // SUMPRODUCT on matching ranges
        XCTAssertEqual(eval.evaluate("=SUMPRODUCT(B1:B2, C1:C2)"), .number(110))
        // Complex array expression inside SUMPRODUCT must return #NAME? (not fake #VALUE!) so Excel/Calc handles it
        XCTAssertEqual(eval.evaluate("=SUMPRODUCT((D1:D2=\"Open\")*(B1:B2))"), .error("#NAME?"))
        // Unquoted numeric sheet name like =2024!D5 has trailing tokens and must return #VALUE! (not 2024)
        XCTAssertEqual(eval.evaluate("=2024!D5"), .error("#VALUE!"))
        // Array/range expressions like =(B1:B2)*(C1:C2) must return #NAME? (not fake #VALUE!)
        XCTAssertEqual(eval.evaluate("=SUM((B1:B2)*(C1:C2))"), .error("#NAME?"))
        // Mismatched range shapes in SUMPRODUCT / COUNTIFS must return #VALUE!
        XCTAssertEqual(eval.evaluate("=SUMPRODUCT(B1:B2, B1:C1)"), .error("#VALUE!"))
        XCTAssertEqual(eval.evaluate("=COUNTIFS(E1:E2, 2024, D1:E1, \"open\")"), .error("#VALUE!"))
        // Overflow double in integer argument must return #VALUE! rather than trapping
        XCTAssertEqual(eval.evaluate("=LEFT(A1, 1e25)"), .error("#VALUE!"))
        // Excel 1900 date serial parity (1900-01-01 = 1, serial 60 = 1900-02-29)
        XCTAssertEqual(eval.evaluate("=DATE(1900, 1, 1)"), .number(1))
        XCTAssertEqual(eval.evaluate("=YEAR(1)"), .number(1900))
        XCTAssertEqual(eval.evaluate("=MONTH(1)"), .number(1))
        XCTAssertEqual(eval.evaluate("=DAY(1)"), .number(1))
        XCTAssertEqual(eval.evaluate("=DATE(-1, 1, 1)"), .error("#NUM!"))
        // Unsupported inner function inside MID must propagate #NAME? rather than turning into fake #VALUE!
        XCTAssertEqual(eval.evaluate("=MID(A1, UNKNOWNFUNC(A1), 4)"), .error("#NAME?"))
        // COUNTIFS
        XCTAssertEqual(eval.evaluate("=COUNTIFS(E1:E2, 2024, D1:D2, \"open\")"), .number(1))
        // SUBSTITUTE and DATE/YEAR/MONTH/DAY
        XCTAssertEqual(eval.evaluate("=SUBSTITUTE(\"a-b-c\", \"-\", \"/\", 2)"), .string("a-b/c"))
        let serial = eval.evaluate("=DATE(2024, 3, 15)")
        XCTAssertEqual(eval.evaluate("=YEAR(DATE(2024, 3, 15))"), .number(2024))
        XCTAssertEqual(eval.evaluate("=MONTH(DATE(2024, 3, 15))"), .number(3))
        XCTAssertEqual(eval.evaluate("=DAY(DATE(2024, 3, 15))"), .number(15))
        if case .number(let n) = serial { XCTAssertGreaterThan(n, 45_000) } else { XCTFail("Expected serial date number") }
    }

    func testSpreadsheetAppendRowsClearCellsAndDeleteSheet() throws {
        let dir = try makeTempDir("xlsx-extra-ops")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xlsxURL = dir.appendingPathComponent("ops.xlsx")

        let xl = SpreadsheetExtension()
        let created = try xl.create(
            at: xlsxURL,
            spec: DocumentCreateSpec(
                title: "Summary",
                operations: [
                    DocumentOperation(op: "append_rows", params: [
                        "sheet": .string("Summary"),
                        "rows": .array([
                            .array([.string("Item"), .string("Value")]),
                            .array([.string("A"), .int(10)]),
                            .array([.string("B"), .int(25)]),
                        ]),
                    ]),
                    DocumentOperation(op: "add_sheet", params: ["sheet": .string("Temp")]),
                ]
            )
        )
        try created.proposedBytes.write(to: xlsxURL)
        let edited = try xl.planEdit(
            at: xlsxURL,
            operations: [
                DocumentOperation(op: "clear_cells", params: [
                    "sheet": .string("Summary"),
                    "cells": .array([.string("B2")]),
                ]),
                DocumentOperation(op: "delete_sheet", params: ["name": .string("Temp")]),
            ],
            options: DocumentEditOptions()
        )
        try edited.proposedBytes.write(to: xlsxURL)
        let outline = try xl.outline(at: xlsxURL)
        XCTAssertEqual(outline.sections.map(\.title), ["Summary"])
        let readRes = try xl.read(at: xlsxURL, request: DocumentReadRequest(section: "Summary"))
        XCTAssertTrue(readRes.text.contains("25"))
        XCTAssertFalse(readRes.text.contains("| 10 |"))
        XCTAssertTrue(xl.validate(at: xlsxURL).isEmpty)
    }

    func testPDFCreateSupportsMergeAndExtractPagesWithSource() throws {
        let dir = try makeTempDir("pdf-create-merge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = PDFExtension()
        let aURL = dir.appendingPathComponent("a.pdf")
        let bURL = dir.appendingPathComponent("b.pdf")
        let mergedURL = dir.appendingPathComponent("merged.pdf")
        let extractedURL = dir.appendingPathComponent("extracted.pdf")

        let planA = try ext.create(at: aURL, spec: DocumentCreateSpec(title: "Alpha", operations: [
            DocumentOperation(op: "add_paragraph", params: ["text": .string("Alpha receipt 172.40")]),
        ]))
        try planA.proposedBytes.write(to: aURL)

        let planB = try ext.create(at: bURL, spec: DocumentCreateSpec(title: "Beta", operations: [
            DocumentOperation(op: "add_paragraph", params: ["text": .string("Beta receipt 136.20")]),
        ]))
        try planB.proposedBytes.write(to: bURL)

        let mergedPlan: DocumentEditPlan
        do {
            mergedPlan = try ext.create(at: mergedURL, spec: DocumentCreateSpec(
                title: nil,
                operations: [
                    DocumentOperation(op: "merge", params: ["paths": .array([.string(aURL.path), .string(bURL.path)])]),
                    DocumentOperation(op: "rotate_pages", params: ["pages": .array([.int(2)]), "degrees": .int(180)]),
                ],
                options: DocumentEditOptions(allowedRoot: dir)
            ))
        } catch let err as DocumentError where err.message.contains("requires 'qpdf'") {
            throw XCTSkip("PDF merge requires qpdf on platforms without PDFKit")
        }
        try mergedPlan.proposedBytes.write(to: mergedURL)
        let mergedRead = try ext.read(at: mergedURL, request: DocumentReadRequest())
        XCTAssertEqual(mergedRead.totalUnits, 2, "Merged PDF must have 2 pages, not an empty 1-page stub")
        XCTAssertTrue(mergedRead.text.contains("172.40") && mergedRead.text.contains("136.20"), "Merged text missing: \(mergedRead.text)")

        // Merge with relative filenames and allowedRoot == nil must resolve relative to target URL's directory (not /tmp).
        let relMergedURL = dir.appendingPathComponent("rel_merged.pdf")
        let relMergedPlan = try ext.create(at: relMergedURL, spec: DocumentCreateSpec(
            title: nil,
            operations: [
                DocumentOperation(op: "merge", params: ["paths": .array([.string("a.pdf"), .string("b.pdf")])]),
            ],
            options: DocumentEditOptions(allowedRoot: nil)
        ))
        try relMergedPlan.proposedBytes.write(to: relMergedURL)
        let relRead = try ext.read(at: relMergedURL, request: DocumentReadRequest())
        XCTAssertEqual(relRead.totalUnits, 2, "Relative merge without allowedRoot must preserve both pages")

        let extractedPlan = try ext.create(at: extractedURL, spec: DocumentCreateSpec(
            title: nil,
            operations: [
                DocumentOperation(op: "extract_pages", params: [
                    "source": .string(mergedURL.path),
                    "pages": .array([.int(2)]),
                ]),
            ],
            options: DocumentEditOptions(allowedRoot: dir)
        ))
        try extractedPlan.proposedBytes.write(to: extractedURL)
        let extRead = try ext.read(at: extractedURL, request: DocumentReadRequest())
        XCTAssertEqual(extRead.totalUnits, 1)
        XCTAssertTrue(extRead.text.contains("136.20"))
        // Verify cross-platform PurePDFParser also respects the rewritten /Pages tree (excluding orphaned page streams).
        let pureExtractedPages = PurePDFParser.extractPages(from: extractedPlan.proposedBytes)
        XCTAssertEqual(pureExtractedPages.count, 1)
        XCTAssertTrue(pureExtractedPages[0].contains("136.20"))
        XCTAssertFalse(pureExtractedPages[0].contains("172.40"))

        // extract_pages with create: true and NO source must fail loudly rather than writing a blank stub.
        XCTAssertThrowsError(try ext.create(at: dir.appendingPathComponent("bad.pdf"), spec: DocumentCreateSpec(
            title: nil,
            operations: [DocumentOperation(op: "extract_pages", params: ["pages": .array([.int(1)])])],
            options: DocumentEditOptions(allowedRoot: dir)
        )))

        // Redacting sensitive tokens from a merged PDF must purge the targets while preserving untouched text.
        let secretA = dir.appendingPathComponent("rec_a.pdf")
        let secretB = dir.appendingPathComponent("rec_b.pdf")
        try ext.create(at: secretA, spec: DocumentCreateSpec(
            title: "Receipt A",
            operations: [
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Receipt DE-RAIL-88219")]),
                DocumentOperation(op: "add_paragraph", params: ["text": .string("IBAN: DE89370400440532013000")]),
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Grand Total: 172.40 EUR")]),
            ]
        )).proposedBytes.write(to: secretA)
        try ext.create(at: secretB, spec: DocumentCreateSpec(
            title: "Receipt B",
            operations: [
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Receipt BE-2026-0094")]),
                DocumentOperation(op: "add_paragraph", params: ["text": .string("IBAN: BE68539007547034")]),
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Grand Total: 136.20 EUR")]),
            ]
        )).proposedBytes.write(to: secretB)
        let redactedURL = dir.appendingPathComponent("redacted_travel.pdf")
        let mergeThenRedact = try ext.create(at: redactedURL, spec: DocumentCreateSpec(
            title: nil,
            operations: [
                DocumentOperation(op: "merge", params: ["paths": .array([.string("rec_a.pdf"), .string("rec_b.pdf")])]),
                DocumentOperation(op: "redact_text", params: ["terms": .array([
                    .string("DE89370400440532013000"),
                    .string("BE68539007547034"),
                ])]),
            ],
            options: DocumentEditOptions(allowedRoot: dir)
        ))
        try mergeThenRedact.proposedBytes.write(to: redactedURL)
        let redactedRead = try ext.read(at: redactedURL, request: DocumentReadRequest())
        XCTAssertEqual(redactedRead.totalUnits, 2)
        XCTAssertFalse(redactedRead.text.contains("DE89370400440532013000"))
        XCTAssertFalse(redactedRead.text.contains("BE68539007547034"))
        XCTAssertTrue(redactedRead.text.contains("DE-RAIL-88219"), "Must preserve untouched receipt ID: \(redactedRead.text)")
        XCTAssertTrue(redactedRead.text.contains("BE-2026-0094"), "Must preserve untouched receipt ID: \(redactedRead.text)")
        XCTAssertTrue(redactedRead.text.contains("172.40") && redactedRead.text.contains("136.20"), "Must preserve totals: \(redactedRead.text)")

        // Quartz/PDFKit-style mid-line BT..ET and multi-line TJ arrays must also redact surgically.
        let quartzStream = """
        /P << /MCID 0 >> BDC BT 12 0 0 12 72 720 Tm /F1.0 1 Tf [ (Receipt ) 1 (DE-RAIL-88219) ] TJ ET EMC
        /P << /MCID 1 >> BDC BT 12 0 0 12 72 700 Tm /F1.0 1 Tf [ (IBAN: ) 1 (DE89370400)
        (440532013000) ] TJ ET EMC /P << /MCID 2 >> BDC BT 12 0 0 12 72 680 Tm /F1.0 1 Tf [ (Total 172.40) ] TJ ET EMC
        """
        let quartzPDF = """
        %PDF-1.4
        1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
        3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1.0 5 0 R >> >> >> endobj
        4 0 obj << /Length \(quartzStream.utf8.count) >>
        stream
        \(quartzStream)
        endstream
        endobj
        5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj
        xref
        0 6
        0000000000 65535 f 
        0000000009 00000 n 
        0000000058 00000 n 
        0000000115 00000 n 
        0000000240 00000 n 
        0000000600 00000 n 
        trailer << /Size 6 /Root 1 0 R >>
        startxref
        670
        %%EOF
        """
        let (quartzRedacted, qHits) = try PurePDFEditor.redactText(
            data: Data(quartzPDF.utf8),
            terms: ["DE89370400440532013000"]
        )
        XCTAssertEqual(qHits, 1, "Quartz-style mid-line BT..ET + wrapped TJ must be redacted")
        let qText = PurePDFParser.extractPages(from: quartzRedacted).joined(separator: "\n")
        XCTAssertFalse(qText.contains("DE89370400440532013000"))
        XCTAssertTrue(qText.contains("DE-RAIL-88219"), "Sibling MCID BT..ET must survive: \(qText)")
        XCTAssertTrue(qText.contains("172.40"), "Trailing inline MCID BT..ET must survive: \(qText)")
    }
}
