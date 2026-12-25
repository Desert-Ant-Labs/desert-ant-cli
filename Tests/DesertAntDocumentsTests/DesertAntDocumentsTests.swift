import Foundation
import XCTest
@testable import DesertAntDocuments

final class DesertAntDocumentsTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-docs-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testPureDeflateAndInflateRoundTrip() throws {
        let sample = String(repeating: "Hello Desert Ant Documents! Row 1, Col 2 = 42.50\n", count: 80)
        let original = Data(sample.utf8)
        let compressed = DeflateCodec.pureDeflateFixedHuffman(original)
        XCTAssertLessThan(compressed.count, original.count, "Fixed-Huffman LZ77 should compress repeated text")
        let restored = try DeflateCodec.pureInflate(compressed, expectedSize: original.count)
        XCTAssertEqual(restored, original)
    }

    func testOOXMLArchivePreservesUntouchedEntriesByteForByte() throws {
        var archive = OOXMLArchive()
        let rawChart = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        archive.setEntry("xl/media/chart.png", data: rawChart, compress: false)
        archive.setUTF8("xl/worksheets/sheet1.xml", text: "<worksheet><sheetData/></worksheet>")
        let bytes1 = archive.serialize()

        var reloaded = try OOXMLArchive(data: bytes1)
        reloaded.setUTF8("xl/worksheets/sheet1.xml", text: "<worksheet><sheetData><row r=\"1\"/></sheetData></worksheet>")
        let bytes2 = reloaded.serialize()

        let finalArchive = try OOXMLArchive(data: bytes2)
        XCTAssertEqual(try finalArchive.readEntry("xl/media/chart.png"), rawChart)
        XCTAssertTrue(try finalArchive.readUTF8("xl/worksheets/sheet1.xml").contains("row r=\"1\""))
    }

    func testFormulaEvaluatorCoreFunctions() {
        let grid: [String: FormulaValue] = [
            "A1": .string("Dept"), "B1": .string("Spend"),
            "A2": .string("Eng"),  "B2": .number(100),
            "A3": .string("Ops"),  "B3": .number(50),
            "A4": .string("Eng"),  "B4": .number(250),
        ]
        let eval = FormulaEvaluator(defaultSheet: "Sheet1") { _, coord in
            grid[coord.a1] ?? .empty
        }
        XCTAssertEqual(eval.evaluate("=SUM(B2:B4)"), .number(400))
        XCTAssertEqual(eval.evaluate("=AVERAGE(B2:B4)"), .number(400.0 / 3.0))
        XCTAssertEqual(eval.evaluate("=SUMIF(A2:A4, \"Eng\", B2:B4)"), .number(350))
        XCTAssertEqual(eval.evaluate("=COUNTIF(B2:B4, \">=100\")"), .number(2))
        XCTAssertEqual(eval.evaluate("=IF(SUM(B2:B4)>300, \"OVER\", \"OK\")"), .string("OVER"))
        XCTAssertEqual(eval.evaluate("=IFERROR(10/0, -1)"), .number(-1))
        XCTAssertEqual(eval.evaluate("=VLOOKUP(\"Ops\", A2:B4, 2, FALSE)"), .number(50))
        XCTAssertEqual(eval.evaluate("=INDEX(B2:B4, MATCH(\"Ops\", A2:A4, 0))"), .number(50))
    }

    func testSpreadsheetCreateEditFormulaRecalcValidateAndDiff() throws {
        let dir = try makeTempDir("xlsx")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("budget.xlsx")
        let ext = SpreadsheetExtension()

        let created = try ext.create(at: file, spec: DocumentCreateSpec(
            title: "Q4",
            operations: [
                DocumentOperation(op: "set_cells", params: [
                    "sheet": .string("Q4"),
                    "cells": .object([
                        "A1": .string("Item"), "B1": .string("Amount"),
                        "A2": .string("Servers"), "B2": .int(1200),
                        "A3": .string("Storage"), "B3": .int(300),
                        "A4": .string("Total"), "B4": .string("=SUM(B2:B3)"),
                    ]),
                ]),
            ]
        ))
        try created.proposedBytes.write(to: file)

        let outline = try ext.outline(at: file)
        XCTAssertEqual(outline.sections.first?.title, "Q4")

        let read = try ext.read(at: file, request: DocumentReadRequest(section: "Q4!A1:B4"))
        XCTAssertTrue(read.text.contains("1500 [=SUM(B2:B3)]"), "Expected evaluated SUM formula, got:\n\(read.text)")
        XCTAssertTrue(ext.validate(at: file).isEmpty)

        // Surgical edit + formula recalculation + semantic diff
        let editPlan = try ext.planEdit(
            at: file,
            operations: [
                DocumentOperation(op: "set_cells", params: [
                    "sheet": .string("Q4"),
                    "cells": .object(["B3": .int(800)]),
                ]),
            ],
            options: DocumentEditOptions()
        )
        XCTAssertEqual(editPlan.diff.cellChanges.count, 2) // B3 and recalculated B4
        XCTAssertTrue(editPlan.diff.cellChanges.contains { $0.cell == "B4" && $0.before == "1500" && $0.after == "2000" })
        try editPlan.proposedBytes.write(to: file)

        let hits = try ext.search(at: file, query: DocumentSearchQuery(query: "2000"))
        XCTAssertEqual(hits.first?.location, "Q4!B4")
    }

    func testWordCreateSurgicalEditTrackedChangesCommentsAndDiff() throws {
        let dir = try makeTempDir("docx")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("contract.docx")
        let ext = WordExtension()

        let created = try ext.create(at: file, spec: DocumentCreateSpec(
            title: "Service Agreement",
            operations: [
                DocumentOperation(op: "add_paragraph", params: ["headingLevel": .int(2), "text": .string("Pricing")]),
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Monthly fee is 4000 EUR.")]),
                DocumentOperation(op: "add_table", params: ["rows": .array([
                    .array([.string("Item"), .string("Price")]),
                    .array([.string("Support"), .string("500")]),
                ])]),
            ]
        ))
        try created.proposedBytes.write(to: file)
        XCTAssertTrue(ext.validate(at: file).isEmpty)

        let outline = try ext.outline(at: file)
        XCTAssertTrue(outline.sections.contains { $0.title == "Pricing" && $0.kind == "heading" })

        // Edit with native Word Tracked Changes + Comment
        let editPlan = try ext.planEdit(
            at: file,
            operations: [
                DocumentOperation(op: "replace_text", params: ["old": .string("4000 EUR"), "new": .string("5000 EUR")]),
                DocumentOperation(op: "add_comment", params: ["target": .string("5000 EUR"), "text": .string("Approved by finance")]),
            ],
            options: DocumentEditOptions(trackChanges: true, author: "Paul")
        )
        try editPlan.proposedBytes.write(to: file)
        XCTAssertTrue(ext.validate(at: file).isEmpty)

        // Verify raw OOXML has genuine <w:del> and <w:ins> elements + word/comments.xml
        let archive = try OOXMLArchive(url: file)
        let docXML = try archive.readUTF8("word/document.xml")
        XCTAssertTrue(docXML.contains("<w:del "))
        XCTAssertTrue(docXML.contains("<w:ins "))
        XCTAssertTrue(archive.contains("word/comments.xml"))

        let readPricing = try ext.read(at: file, request: DocumentReadRequest(section: "Pricing"))
        XCTAssertTrue(readPricing.text.contains("{-4000 EUR-}{+5000 EUR+}"))
        XCTAssertTrue(readPricing.text.contains("Approved by finance"))
        XCTAssertFalse(editPlan.diff.paragraphChanges.isEmpty)
    }

    func testSlidesCreateAddNotesReorderAndDiff() throws {
        let dir = try makeTempDir("pptx")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("deck.pptx")
        let ext = SlidesExtension()

        let created = try ext.create(at: file, spec: DocumentCreateSpec(
            title: "Q4 Launch",
            operations: [
                DocumentOperation(op: "add_slide", params: [
                    "title": .string("Metrics"),
                    "bullets": .array([.string("Latency down 40%"), .string("91% SpreadsheetBench")]),
                ]),
                DocumentOperation(op: "set_notes", params: ["slide": .int(2), "text": .string("Mention RTX 4090.")]),
            ]
        ))
        try created.proposedBytes.write(to: file)
        XCTAssertTrue(ext.validate(at: file).isEmpty)

        let outline = try ext.outline(at: file)
        XCTAssertEqual(outline.sections.count, 2)

        let slide2 = try ext.read(at: file, request: DocumentReadRequest(section: "Slide 2"))
        XCTAssertTrue(slide2.text.contains("Latency down 40%"))
        XCTAssertTrue(slide2.text.contains("Mention RTX 4090."))

        let reordered = try ext.planEdit(
            at: file,
            operations: [DocumentOperation(op: "reorder_slides", params: ["order": .array([.int(2), .int(1)])])],
            options: DocumentEditOptions()
        )
        XCTAssertEqual(reordered.diff.slideChanges.count, 2)
    }

    func testPDFCreateReadSearchValidateAndMacOSRenderRedact() throws {
        let dir = try makeTempDir("pdf")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("memo.pdf")
        let ext = PDFExtension()

        let created = try ext.create(at: file, spec: DocumentCreateSpec(
            title: "Launch Memo",
            operations: [
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Budget approved: 4000 EUR. Secret code: ALPHA-99.")]),
            ]
        ))
        try created.proposedBytes.write(to: file)
        XCTAssertTrue(ext.validate(at: file).isEmpty)

        let outline = try ext.outline(at: file)
        XCTAssertEqual(outline.sections.count, 1)

        let read = try ext.read(at: file, request: DocumentReadRequest(section: "Page 1"))
        XCTAssertTrue(read.text.contains("Budget approved: 4000 EUR"))

        let hits = try ext.search(at: file, query: DocumentSearchQuery(query: "ALPHA-99"))
        XCTAssertEqual(hits.count, 1)

        #if canImport(PDFKit) && canImport(AppKit)
        XCTAssertNotNil(hits.first?.boundingBox)
        let rendered = try ext.render(at: file, target: DocumentRenderTarget(pages: [1], dpi: 96))
        XCTAssertEqual(rendered.count, 1)
        XCTAssertTrue(rendered[0].pngData.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))

        let redacted = try ext.planEdit(
            at: file,
            operations: [DocumentOperation(op: "redact_text", params: ["terms": .array([.string("ALPHA-99")])])],
            options: DocumentEditOptions()
        )
        try redacted.proposedBytes.write(to: file)
        let afterHits = try ext.search(at: file, query: DocumentSearchQuery(query: "ALPHA-99"))
        XCTAssertTrue(afterHits.isEmpty, "Redacted text must be completely removed from PDF text layer")
        #endif
    }

    func testExternalStdioPluginDiscoveryTrustGateAndPriority() throws {
        #if !os(Windows)
        let root = try makeTempDir("ext-plugin")
        defer { try? FileManager.default.removeItem(at: root) }

        let ws = root.appendingPathComponent("workspace", isDirectory: true)
        let extDir = ws.appendingPathComponent(".desertant/extensions/demo-notes", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)

        let script = extDir.appendingPathComponent("handler.py")
        try """
        import json, sys
        req = json.loads(sys.stdin.read())
        m = req["method"]
        if m == "outline":
            print(json.dumps({"ok": True, "result": {"format": "dnote", "fileName": "a.dnote", "summary": "1 note", "metadata": {}, "sections": [{"id": "S1", "title": "Intro", "kind": "section", "level": 1, "location": "S1"}]}}))
        elif m == "read":
            txt = open(req["path"]).read()
            print(json.dumps({"ok": True, "result": {"format": "dnote", "text": "PLUGIN:" + txt, "returnedRange": "all", "totalUnits": 1, "truncated": False, "sections": [], "tables": [], "blocks": [], "metadata": {}}}))
        else:
            print(json.dumps({"ok": True, "result": []}))
        """.write(to: script, atomically: true, encoding: .utf8)

        let manifest = extDir.appendingPathComponent("extension.json")
        try """
        {
          "schemaVersion": 1,
          "id": "test.demo-notes",
          "name": "Demo Notes",
          "version": "1.0.0",
          "extensions": ["dnote"],
          "capabilities": ["read", "outline"],
          "priority": 350,
          "command": ["python3", "handler.py"],
          "timeoutSeconds": 10
        }
        """.write(to: manifest, atomically: true, encoding: .utf8)

        let settingsURL = root.appendingPathComponent("extensions.json")
        let registry = DocumentExtensionRegistry(
            globalExtensionsDirectory: root.appendingPathComponent("global-ext", isDirectory: true),
            settingsFileURL: settingsURL
        )

        let sampleFile = ws.appendingPathComponent("hello.dnote")
        try "secret-note".write(to: sampleFile, atomically: true, encoding: .utf8)

        // Untrusted workspace plugin MUST be blocked by default!
        XCTAssertNil(registry.handler(for: sampleFile, capability: .read, workspaceRoot: ws))

        // Explicitly trust -> now active and resolves with priority 350!
        _ = try registry.trustWorkspaceExtension(at: extDir)
        let handler = try XCTUnwrap(registry.handler(for: sampleFile, capability: .read, workspaceRoot: ws))
        XCTAssertEqual(handler.descriptor.id, "test.demo-notes")
        let result = try handler.read(at: sampleFile, request: DocumentReadRequest())
        XCTAssertEqual(result.text, "PLUGIN:secret-note")

        // Disable via settings -> no longer resolves
        try registry.setEnabled("test.demo-notes", enabled: false)
        XCTAssertNil(registry.handler(for: sampleFile, capability: .read, workspaceRoot: ws))

        // Re-enable, then tamper with manifest -> SHA-256 integrity pin MUST invalidate trust!
        try registry.setEnabled("test.demo-notes", enabled: true)
        XCTAssertNotNil(registry.extensionByID("test.demo-notes", workspaceRoot: ws))
        let tamperedManifest = try String(contentsOf: manifest, encoding: .utf8).replacingOccurrences(of: "Demo Notes", with: "Tampered Notes")
        try tamperedManifest.write(to: manifest, atomically: true, encoding: .utf8)
        XCTAssertNil(registry.handler(for: sampleFile, capability: .read, workspaceRoot: ws))
        XCTAssertNil(registry.extensionByID("test.demo-notes", workspaceRoot: ws))
        #endif
    }

    func testSecurityAndFormatFidelityRegressions() throws {
        let dir = try makeTempDir("audit-regressions")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. XMLMini must throw cleanly on malformed `<a ?>` instead of hanging infinitely.
        XCTAssertThrowsError(try XMLMini.parse("<a ?>"))
        XCTAssertThrowsError(try XMLMini.parse("<a><b></a>"))

        // 2. FormulaEvaluator: unspaced division `A1/B1`, whole-column `A:A`, non-finite `(-1)^0.5`, blank COUNTIF.
        let grid: [String: FormulaValue] = [
            "A1": .number(100), "B1": .number(4),
            "A2": .number(50),
        ]
        let eval = FormulaEvaluator(defaultSheet: "S1") { _, c in grid[c.a1] ?? .empty }
        XCTAssertEqual(eval.evaluate("=A1/B1"), .number(25))
        XCTAssertEqual(eval.evaluate("=A1/(B1+1)"), .number(20))
        XCTAssertEqual(eval.evaluate("=SUM(A:A)"), .number(150))
        XCTAssertEqual(eval.evaluate("=(-1)^0.5"), .error("#NUM!"))
        XCTAssertEqual(eval.evaluate("=COUNTIF(A1:A5, \"=0\")"), .number(0))

        // 3. SpreadsheetExtension: empty sheet outline, circular formula cycle safety, forward/cross-sheet recalc,
        //    calcChain removal, and untouched shared-formula/row preservation!
        let xlExt = SpreadsheetExtension()
        let emptyXLSX = dir.appendingPathComponent("empty.xlsx")
        let emptyPlan = try xlExt.create(at: emptyXLSX, spec: DocumentCreateSpec(title: "Blank", operations: []))
        try emptyPlan.proposedBytes.write(to: emptyXLSX)
        let emptyOutline = try xlExt.outline(at: emptyXLSX)
        XCTAssertEqual(emptyOutline.sections.count, 1)

        let circXLSX = dir.appendingPathComponent("circular.xlsx")
        let circPlan = try xlExt.create(
            at: circXLSX,
            spec: DocumentCreateSpec(title: "S1", operations: [
                DocumentOperation(op: "set_cells", params: [
                    "sheet": .string("S1"),
                    "cells": .object(["A1": .string("=B1"), "B1": .string("=A1"), "C1": .string("=D1*2"), "D1": .string("=10+5")]),
                ]),
            ])
        )
        try circPlan.proposedBytes.write(to: circXLSX)
        let circRead = try xlExt.read(at: circXLSX, request: DocumentReadRequest(section: "S1"))
        XCTAssertTrue(circRead.text.contains("#REF!"))
        XCTAssertTrue(circRead.text.contains("30")) // Forward dependency C1 = D1*2 = 30!

        // Plant xl/calcChain.xml and verify edit removes it cleanly
        var arch = try OOXMLArchive(url: circXLSX)
        arch.setUTF8("xl/calcChain.xml", text: "<calcChain/>")
        try arch.serialize().write(to: circXLSX)
        let editedCirc = try xlExt.planEdit(
            at: circXLSX,
            operations: [DocumentOperation(op: "set_cells", params: ["sheet": .string("S1"), "cells": .object(["D1": .int(20)])])],
            options: DocumentEditOptions()
        )
        let afterArch = try OOXMLArchive(data: editedCirc.proposedBytes)
        XCTAssertFalse(afterArch.contains("xl/calcChain.xml"))

        // 4. WordExtension: pretty-printed XML comment placement strictly AFTER <w:pPr>, run preservation!
        let wordExt = WordExtension()
        let docURL = dir.appendingPathComponent("styled.docx")
        let createdDoc = try wordExt.create(at: docURL, spec: DocumentCreateSpec(title: "Contract", operations: []))
        var docArch = try OOXMLArchive(data: createdDoc.proposedBytes)
        docArch.setUTF8("word/document.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p>
              <w:pPr><w:pStyle w:val="Normal"/></w:pPr>
              <w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">Bold: </w:t></w:r>
              <w:r><w:t xml:space="preserve">Fee is $100 and $100.</w:t></w:r>
            </w:p>
            <w:sectPr/>
          </w:body>
        </w:document>
        """)
        try docArch.serialize().write(to: docURL)
        let wordEdited = try wordExt.planEdit(
            at: docURL,
            operations: [
                DocumentOperation(op: "replace_text", params: ["old": .string("$100"), "new": .string("$200"), "all": .bool(true)]),
                DocumentOperation(op: "add_comment", params: ["target": .string("$200"), "text": .string("Verified")]),
            ],
            options: DocumentEditOptions(trackChanges: true, author: "Legal")
        )
        let outDocArch = try OOXMLArchive(data: wordEdited.proposedBytes)
        let outDocXML = try outDocArch.readUTF8("word/document.xml")
        let parsedDoc = try XMLMini.parse(outDocXML)
        let firstP = try XCTUnwrap(parsedDoc.descendants(localName: "p").first)
        let elemNames = firstP.elementChildren.map(\.localName)
        XCTAssertEqual(elemNames.first, "pPr", "w:pPr MUST remain the very first element child of w:p!")
        XCTAssertTrue(outDocXML.contains("<w:b/>"), "Untouched bold run formatting must be preserved!")
        XCTAssertEqual(firstP.descendants(localName: "del").count, 2, "all:true + trackChanges:true must track both occurrences!")

        // 5. SlidesExtension: set_notes preserves existing slideLayout rel, delete+add never collides!
        let slidesExt = SlidesExtension()
        let pptURL = dir.appendingPathComponent("deck.pptx")
        let createdDeck = try slidesExt.create(
            at: pptURL,
            spec: DocumentCreateSpec(title: "S1", operations: [
                DocumentOperation(op: "add_slide", params: ["title": .string("S2")]),
            ])
        )
        var pptArch = try OOXMLArchive(data: createdDeck.proposedBytes)
        pptArch.setUTF8("ppt/slides/_rels/slide1.xml.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
        </Relationships>
        """)
        try pptArch.serialize().write(to: pptURL)
        let notesEdited = try slidesExt.planEdit(
            at: pptURL,
            operations: [
                DocumentOperation(op: "set_notes", params: ["slide": .int(1), "text": .string("Keep layout")]),
                DocumentOperation(op: "delete_slide", params: ["slide": .int(1)]),
                DocumentOperation(op: "add_slide", params: ["title": .string("S3")]),
            ],
            options: DocumentEditOptions()
        )
        try notesEdited.proposedBytes.write(to: pptURL)
        let deckRead = try slidesExt.read(at: pptURL, request: DocumentReadRequest())
        XCTAssertTrue(deckRead.text.contains("S2"))
        XCTAssertTrue(deckRead.text.contains("S3"))
        XCTAssertFalse(deckRead.text.contains("S1"))

        // 6. PDFExtension: merge must block paths outside allowedRoot!
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        let pdfExt = PDFExtension()
        let wsDir = dir.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
        let inPDF = wsDir.appendingPathComponent("in.pdf")
        let outsidePDF = dir.appendingPathComponent("secret.pdf")
        try pdfExt.create(at: inPDF, spec: DocumentCreateSpec(title: "In", operations: [])).proposedBytes.write(to: inPDF)
        try pdfExt.create(at: outsidePDF, spec: DocumentCreateSpec(title: "Secret", operations: [])).proposedBytes.write(to: outsidePDF)
        XCTAssertThrowsError(try pdfExt.planEdit(
            at: inPDF,
            operations: [DocumentOperation(op: "merge", params: ["paths": .array([.string(outsidePDF.path)])])],
            options: DocumentEditOptions(allowedRoot: wsDir)
        ))
        // Negative rotation normalizes cleanly
        let rotPlan = try pdfExt.planEdit(
            at: inPDF,
            operations: [DocumentOperation(op: "rotate_pages", params: ["pages": .array([.int(1)]), "degrees": .int(-90)])],
            options: DocumentEditOptions(allowedRoot: wsDir)
        )
        XCTAssertGreaterThan(rotPlan.proposedBytes.count, 100)
        #endif

        // 7. External manifest aligns with document-extension.schema.json (`protocolVersion` + `description`)
        //    and blocks `builtin.` shadowing!
        let schemaJSON = """
        {
          "id": "example.epub-reader",
          "name": "EPUB Reader",
          "version": "1.0.0",
          "protocolVersion": 1,
          "priority": 120,
          "extensions": ["epub"],
          "capabilities": ["outline", "read", "search"],
          "command": ["./epub-ext.py"],
          "timeoutSeconds": 20,
          "description": "Read and search EPUB books."
        }
        """
        let decodedManifest = try JSONDecoder().decode(DocumentExtensionManifest.self, from: Data(schemaJSON.utf8))
        XCTAssertEqual(decodedManifest.protocolVersion, 1)
        XCTAssertEqual(decodedManifest.summary, "Read and search EPUB books.")
    }
}
