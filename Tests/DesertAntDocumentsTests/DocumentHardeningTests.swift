import DesertAntDocuments
import Foundation
import XCTest
#if canImport(PDFKit) && canImport(AppKit)
import AppKit
import PDFKit
#endif

/// Adversarial security, real-world OOXML/PDF fidelity, and regression tests for `DesertAntDocuments`.
final class DocumentHardeningTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-docs-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. OOXMLArchive Security Bounds

    func testOOXMLArchiveRejectsZipSlipDuplicatesAndTamperedCRC() throws {
        // Zip-slip entry name
        var badSlash = OOXMLArchive()
        badSlash.setUTF8("../escape.txt", text: "nope", compress: false)
        XCTAssertThrowsError(try OOXMLArchive(data: badSlash.serialize()))

        var badAbs = OOXMLArchive()
        badAbs.setUTF8("/etc/passwd", text: "nope", compress: false)
        XCTAssertThrowsError(try OOXMLArchive(data: badAbs.serialize()))

        // Tampered CRC32
        var valid = OOXMLArchive()
        valid.setUTF8("hello.txt", text: "world", compress: false)
        var bytes = [UInt8](valid.serialize())
        // Flip one byte inside "world" payload while keeping header CRC unchanged
        if let idx = bytes.indices.first(where: { $0 + 5 <= bytes.count && Array(bytes[$0..<($0 + 5)]) == Array("world".utf8) }) {
            bytes[idx] ^= 0x01
        }
        let tampered = try OOXMLArchive(data: Data(bytes))
        XCTAssertThrowsError(try tampered.readUTF8("hello.txt"))

        // Zip bomb (>100:1 ratio over 3 MB of zeros)
        let zeros = Data(repeating: 0, count: 3 * 1024 * 1024)
        let compressedBomb = try DeflateCodec.deflate(zeros)
        XCTAssertLessThan(compressedBomb.count, 35_000)
        XCTAssertThrowsError(try DeflateCodec.inflate(compressedBomb, expectedSize: zeros.count, maxOutputBytes: 4 * 1024 * 1024))
    }

    func testOOXMLArchiveEnforcesMaxEntryLimit() throws {
        var arc = OOXMLArchive()
        let payload = Data(repeating: 0x41, count: 4096)
        arc.setEntry("big.bin", data: payload, compress: true)
        let reopened = try OOXMLArchive(data: arc.serialize())
        XCTAssertThrowsError(try reopened.readEntry("big.bin", maxBytes: 1024))
        XCTAssertEqual(try reopened.readEntry("big.bin", maxBytes: 8192), payload)
    }

    // MARK: - 2. XMLMini Adversarial Inputs

    func testXMLMiniRejectsHostileConstructsWithoutHangOrDoS() throws {
        // Malformed stray character inside tag previously caused a 100% CPU infinite loop
        XCTAssertThrowsError(try XMLMini.parse("<a ?>"))
        // Unquoted attribute
        XCTAssertThrowsError(try XMLMini.parse("<a x=1/>"))
        // Mismatched close tag
        XCTAssertThrowsError(try XMLMini.parse("<a><b></a>"))
        // Illegal NUL entity must never decode to a NUL byte
        let nulNode = try XMLMini.parse("<a x=\"&#0;\"/>")
        XCTAssertFalse((nulNode.attribute("x") ?? "").contains("\0"))
        // Excessive nesting (>512)
        let deep = String(repeating: "<a>", count: 600) + String(repeating: "</a>", count: 600)
        XCTAssertThrowsError(try XMLMini.parse(deep))

        // Unclosed '&' O(n^2) bomb must complete linearly in milliseconds
        let bombText = String(repeating: "&a", count: 30_000)
        let t0 = Date()
        let unescaped = XMLMini.unescape(bombText)
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(unescaped.count, bombText.count)
        XCTAssertLessThan(elapsed, 1.0)

        // Attribute whitespace escaping round-trip
        let node = XMLNode(name: "item", attributes: [("v", "a\tb\nc\r\"d\"&<e>")])
        let serialized = node.serialize()
        XCTAssertTrue(serialized.contains("&#xA;"))
        XCTAssertTrue(serialized.contains("&#xD;"))
        XCTAssertTrue(serialized.contains("&#x9;"))
        let reparsed = try XMLMini.parse(serialized)
        XCTAssertEqual(reparsed.attribute("v"), "a\tb\nc\r\"d\"&<e>")
    }

    // MARK: - 3. External Plugin Security & Schema Fixture

    func testExternalPluginManifestDecodesSchemaFixtureAndBlocksUnsafeConfig() throws {
        let dir = try makeTempDir()

        // 1. Decode real schema fixture format (`protocolVersion` + `description`)
        let fixtureJSON = """
        {
          "protocolVersion": 1,
          "id": "com.example.csv-extra",
          "name": "CSV Extra",
          "version": "1.0.0",
          "description": "Custom tabular handler",
          "extensions": ["tsv", "psv"],
          "capabilities": ["read", "outline", "search"],
          "command": ["python3", "handler.py"],
          "priority": 9999,
          "timeoutSeconds": 15
        }
        """
        let okDir = dir.appendingPathComponent("ok-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: okDir, withIntermediateDirectories: true)
        let okManifest = okDir.appendingPathComponent("extension.json")
        try Data(fixtureJSON.utf8).write(to: okManifest)
        let loaded = try ExternalDocumentExtension.load(manifestURL: okManifest, isWorkspaceLocal: false)
        XCTAssertEqual(loaded.descriptor.id, "com.example.csv-extra")
        XCTAssertEqual(loaded.descriptor.summary, "Custom tabular handler")
        // Priority clamped to 1...500
        XCTAssertEqual(loaded.descriptor.priority, 500)

        // 2. Block reserved builtin.* prefix
        let badBuiltin = fixtureJSON.replacingOccurrences(of: "com.example.csv-extra", with: "builtin.spreadsheet")
        try Data(badBuiltin.utf8).write(to: okManifest)
        XCTAssertThrowsError(try ExternalDocumentExtension.load(manifestURL: okManifest, isWorkspaceLocal: true))

        // 3. Block parent-directory traversal in command (both '/' and '\')
        let badTraversal = fixtureJSON.replacingOccurrences(of: "handler.py", with: "../outside.py")
        try Data(badTraversal.utf8).write(to: okManifest)
        XCTAssertThrowsError(try ExternalDocumentExtension.load(manifestURL: okManifest, isWorkspaceLocal: true))

        let badWinTraversal = fixtureJSON.replacingOccurrences(of: "handler.py", with: "..\\\\outside.py")
        try Data(badWinTraversal.utf8).write(to: okManifest)
        XCTAssertThrowsError(try ExternalDocumentExtension.load(manifestURL: okManifest, isWorkspaceLocal: true))

        // 4. Block symlink escaping extension folder
        let outsideFile = dir.appendingPathComponent("outside.py")
        try Data("print('escaped')".utf8).write(to: outsideFile)
        let linkPath = okDir.appendingPathComponent("linked.py")
        try FileManager.default.createSymbolicLink(at: linkPath, withDestinationURL: outsideFile)
        let badSymlink = fixtureJSON.replacingOccurrences(of: "handler.py", with: "linked.py")
        try Data(badSymlink.utf8).write(to: okManifest)
        XCTAssertThrowsError(try ExternalDocumentExtension.load(manifestURL: okManifest, isWorkspaceLocal: true))
    }

    #if os(macOS) || os(Linux)
    func testExternalPluginSanitizesEnvEnforcesTrustPinAndTimeout() throws {
        let dir = try makeTempDir()
        let ws = dir.appendingPathComponent("ws", isDirectory: true)
        let pluginDir = ws.appendingPathComponent(".desertant/extensions/envcheck", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)

        let scriptURL = pluginDir.appendingPathComponent("plugin.sh")
        let script = """
        #!/bin/sh
        cat >/dev/null
        if [ -n "$OPENAI_API_KEY" ] || [ -n "$DATABASE_URL" ] || [ -n "$HTTP_PROXY" ]; then
          echo '{"ok":true,"result":{"format":"env","fileName":"x.env","summary":"LEAKED","metadata":{},"sections":[]}}'
        else
          echo '{"ok":true,"result":{"format":"env","fileName":"x.env","summary":"CLEAN","metadata":{},"sections":[]}}'
        fi
        """
        try Data(script.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let manifestURL = pluginDir.appendingPathComponent("extension.json")
        let manifest = """
        {
          "protocolVersion": 1,
          "id": "test.envcheck",
          "name": "Env Check",
          "version": "1.0.0",
          "extensions": ["envtest"],
          "capabilities": ["outline"],
          "command": ["./plugin.sh"],
          "timeoutSeconds": 5
        }
        """
        try Data(manifest.utf8).write(to: manifestURL)

        let settingsURL = dir.appendingPathComponent("settings.json")
        let registry = DocumentExtensionRegistry(
            builtIns: [],
            globalExtensionsDirectory: nil,
            settingsFileURL: settingsURL,
            discoverGlobalExtensions: false,
            persistSettings: true
        )

        // Untrusted by default: extensionByID must return nil unless includeUntrusted: true
        XCTAssertNil(registry.extensionByID("test.envcheck", workspaceRoot: ws))
        XCTAssertNotNil(registry.extensionByID("test.envcheck", workspaceRoot: ws, includeUntrusted: true))

        // Trust pins manifest + script SHA-256
        _ = try registry.trustWorkspaceExtension(at: pluginDir)
        guard let trustedExt = registry.extensionByID("test.envcheck", workspaceRoot: ws) else {
            XCTFail("Expected trusted extension")
            return
        }

        // Inject a secret into our process env temporarily and confirm child never sees it
        setenv("OPENAI_API_KEY", "sk-secret-test-value", 1)
        setenv("DATABASE_URL", "postgres://secret", 1)
        defer {
            unsetenv("OPENAI_API_KEY")
            unsetenv("DATABASE_URL")
        }
        let targetFile = ws.appendingPathComponent("sample.envtest")
        try Data("x".utf8).write(to: targetFile)
        let outline = try trustedExt.outline(at: targetFile)
        XCTAssertEqual(outline.summary, "CLEAN")

        // Tampering with plugin.sh invalidates the workspace trust pin immediately
        try Data("#!/bin/sh\necho tampered\n".utf8).write(to: scriptURL)
        XCTAssertNil(registry.extensionByID("test.envcheck", workspaceRoot: ws))

        // Timeout terminates hung plugin cleanly
        let slowDir = dir.appendingPathComponent("slow", isDirectory: true)
        try FileManager.default.createDirectory(at: slowDir, withIntermediateDirectories: true)
        let slowScript = slowDir.appendingPathComponent("slow.sh")
        try Data("#!/bin/sh\nsleep 10\n".utf8).write(to: slowScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowScript.path)
        let slowManifest = slowDir.appendingPathComponent("extension.json")
        try Data("""
        {
          "protocolVersion": 1,
          "id": "test.slow",
          "name": "Slow",
          "version": "1.0.0",
          "extensions": ["slowtest"],
          "capabilities": ["outline"],
          "command": ["./slow.sh"],
          "timeoutSeconds": 1
        }
        """.utf8).write(to: slowManifest)
        let slowExt = try ExternalDocumentExtension.load(manifestURL: slowManifest, isWorkspaceLocal: false)
        XCTAssertThrowsError(try slowExt.outline(at: targetFile))
    }
    #endif

    // MARK: - 4. Spreadsheet Real-World Fidelity

    func testSpreadsheetFormulasCyclesSharedFormulaPreservationAndCalcChainRemoval() throws {
        let dir = try makeTempDir()
        let ext = SpreadsheetExtension()

        // 1. Unspaced division, whole-column range, and circular reference safety
        let calcURL = dir.appendingPathComponent("calc.xlsx")
        let plan = try ext.create(at: calcURL, spec: DocumentCreateSpec(
            title: "Data",
            operations: [
                DocumentOperation(op: "set_cells", params: [
                    "sheet": .string("Data"),
                    "cells": .object([
                        "A1": .int(100),
                        "B1": .int(4),
                        "C1": .string("=A1/B1"),
                        "D1": .string("=A1/(B1+1)"),
                        "A2": .int(50),
                        "E1": .string("=SUM(A:A)"),
                        "F1": .string("=G1+1"),
                        "G1": .string("=F1+1"),
                    ]),
                ]),
            ]
        ))
        try plan.proposedBytes.write(to: calcURL)
        let readRes = try ext.read(at: calcURL, request: DocumentReadRequest(section: "Data"))
        XCTAssertTrue(readRes.text.contains("25")) // 100/4
        XCTAssertTrue(readRes.text.contains("20")) // 100/(4+1)
        XCTAssertTrue(readRes.text.contains("150")) // SUM(A:A)
        XCTAssertTrue(readRes.text.contains("#REF!")) // Circular reference safely broken

        // 2. Rename sheet rewrites cross-sheet formula & empty sheet outline does not crash
        let multiPlan = try ext.planEdit(at: calcURL, operations: [
            DocumentOperation(op: "add_sheet", params: ["name": .string("Summary")]),
            DocumentOperation(op: "set_cells", params: [
                "sheet": .string("Summary"),
                "cells": .object(["A1": .string("=Data!C1*10")]),
            ]),
            DocumentOperation(op: "rename_sheet", params: ["old": .string("Data"), "new": .string("Q4 Data")]),
        ], options: DocumentEditOptions())
        try multiPlan.proposedBytes.write(to: calcURL)
        let summaryRead = try ext.read(at: calcURL, request: DocumentReadRequest(section: "Summary"))
        XCTAssertTrue(summaryRead.text.contains("250"))
        XCTAssertTrue(summaryRead.text.contains("'Q4 Data'!C1*10"))

        // 3. Surgical patch preserves row attributes + shared formula attributes + drops stale calcChain.xml
        var arc = try OOXMLArchive(data: multiPlan.proposedBytes)
        arc.setUTF8("xl/calcChain.xml", text: "<?xml version=\"1.0\"?><calcChain/>")
        arc.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1" ht="28" customHeight="1">
              <c r="A1"><v>10</v></c>
              <c r="B1"><f t="shared" ref="B1:B2" si="0">A1*2</f><v>20</v></c>
            </row>
            <row r="2">
              <c r="A2"><v>5</v></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        let craftedURL = dir.appendingPathComponent("crafted.xlsx")
        try arc.serialize().write(to: craftedURL)
        let edited = try ext.planEdit(at: craftedURL, operations: [
            DocumentOperation(op: "set_cells", params: ["sheet": .string("Q4 Data"), "cells": .object(["A1": .int(15)])]),
        ], options: DocumentEditOptions())
        let outArc = try OOXMLArchive(data: edited.proposedBytes)
        XCTAssertFalse(outArc.contains("xl/calcChain.xml"))
        let sheet1XML = try outArc.readUTF8("xl/worksheets/sheet1.xml")
        XCTAssertTrue(sheet1XML.contains("ht=\"28\""))
        XCTAssertTrue(sheet1XML.contains("t=\"shared\""))
        XCTAssertTrue(sheet1XML.contains("<v>30</v>"))

        // 4. CSV with UTF-8 BOM, CRLF line endings (Eurostat/Windows), and multiline quoted cell
        let csvURL = dir.appendingPathComponent("bom.csv")
        try Data("\u{FEFF}Name,Notes\r\nAlice,\"Line1\nLine2\"\r\nBob,Simple\r\n".utf8).write(to: csvURL)
        let csvRead = try ext.read(at: csvURL, request: DocumentReadRequest())
        XCTAssertEqual(csvRead.totalUnits, 3)
        XCTAssertTrue(csvRead.text.contains("Alice"))
        XCTAssertTrue(csvRead.text.contains("Bob"))
        XCTAssertTrue(csvRead.text.contains("Line1 Line2"))

        // 5. Refuses creating .ods (never writes mislabeled .xlsx)
        XCTAssertThrowsError(try ext.create(at: dir.appendingPathComponent("out.ods"), spec: DocumentCreateSpec(title: "X")))
    }

    // MARK: - 5. Word Real-World Fidelity

    func testWordPreservesRunsCommentsAfterPPrAndODT() throws {
        let dir = try makeTempDir()
        let ext = WordExtension()

        // Craft a DOCX with pretty-printed <w:pPr>, bold run, and untouched hyperlink
        var arc = try OOXMLArchive(data: ext.create(at: dir.appendingPathComponent("seed.docx"), spec: DocumentCreateSpec(title: "Contract")).proposedBytes)
        arc.setUTF8("word/document.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p>
              <w:pPr><w:pStyle w:val="Normal"/></w:pPr>
              <w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">Total fee is $100 </w:t></w:r>
              <w:hyperlink w:anchor="terms"><w:r><w:t>see terms</w:t></w:r></w:hyperlink>
            </w:p>
            <w:sectPr/>
          </w:body>
        </w:document>
        """)
        let docxURL = dir.appendingPathComponent("contract.docx")
        try arc.serialize().write(to: docxURL)

        let plan = try ext.planEdit(at: docxURL, operations: [
            DocumentOperation(op: "replace_text", params: ["old": .string("$100"), "new": .string("$250"), "all": .bool(true)]),
            DocumentOperation(op: "add_comment", params: ["target": .string("Total fee"), "text": .string("Approved by finance")]),
        ], options: DocumentEditOptions(trackChanges: true, author: "Reviewer"))
        let outArc = try OOXMLArchive(data: plan.proposedBytes)
        let docXML = try outArc.readUTF8("word/document.xml")

        // Bold formatting and hyperlink must survive!
        XCTAssertTrue(docXML.contains("<w:b/>"))
        XCTAssertTrue(docXML.contains("<w:hyperlink"))
        XCTAssertTrue(docXML.contains("<w:del"))
        XCTAssertTrue(docXML.contains("<w:ins"))

        // <w:commentRangeStart> MUST appear after </w:pPr>, never before <w:pPr>
        let pPrEnd = try XCTUnwrap(docXML.range(of: "</w:pPr>"))
        let commentStart = try XCTUnwrap(docXML.range(of: "<w:commentRangeStart"))
        XCTAssertGreaterThan(commentStart.lowerBound, pPrEnd.lowerBound)

        // Refuses creating .odt
        XCTAssertThrowsError(try ext.create(at: dir.appendingPathComponent("out.odt"), spec: DocumentCreateSpec(title: "X")))
    }

    // MARK: - 6. Slides Real-World Fidelity

    func testSlidesPreservesRelsAndRunsAndCleansDeletedSlides() throws {
        let dir = try makeTempDir()
        let ext = SlidesExtension()
        let pptxURL = dir.appendingPathComponent("deck.pptx")

        let created = try ext.create(at: pptxURL, spec: DocumentCreateSpec(
            title: "Launch Plan",
            operations: [
                DocumentOperation(op: "add_slide", params: ["title": .string("Metrics"), "bullets": .array([.string("Latency 20ms")])]),
            ]
        ))
        // Inject a slideLayout relationship on slide1 and bold run formatting
        var arc = try OOXMLArchive(data: created.proposedBytes)
        arc.setUTF8("ppt/slides/_rels/slide1.xml.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/>
        </Relationships>
        """)
        arc.setUTF8("ppt/slides/slide1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree>
            <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>
            <p:sp>
              <p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr/><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr><p:spPr/>
              <p:txBody><a:bodyPr/>
                <a:p>
                  <a:r><a:rPr b="1"/><a:t>Launch </a:t></a:r>
                  <a:r><a:rPr i="1"/><a:t>Plan</a:t></a:r>
                </a:p>
              </p:txBody>
            </p:sp>
          </p:spTree></p:cSld>
        </p:sld>
        """)
        try arc.serialize().write(to: pptxURL)

        let edited = try ext.planEdit(at: pptxURL, operations: [
            DocumentOperation(op: "set_notes", params: ["slide": .int(1), "text": .string("Keep it crisp")]),
            DocumentOperation(op: "replace_text", params: ["slide": .int(1), "old": .string("Plan"), "new": .string("Roadmap")]),
            DocumentOperation(op: "delete_slide", params: ["slide": .int(2)]),
        ], options: DocumentEditOptions())
        try edited.proposedBytes.write(to: pptxURL)

        let outArc = try OOXMLArchive(data: edited.proposedBytes)
        let s1Rels = try outArc.readUTF8("ppt/slides/_rels/slide1.xml.rels")
        XCTAssertTrue(s1Rels.contains("slideLayout1.xml"))
        XCTAssertTrue(s1Rels.contains("notesSlide"))
        let s1XML = try outArc.readUTF8("ppt/slides/slide1.xml")
        XCTAssertTrue(s1XML.contains("b=\"1\""))
        XCTAssertTrue(s1XML.contains("i=\"1\""))
        XCTAssertTrue(s1XML.contains("Roadmap"))
        XCTAssertFalse(outArc.contains("ppt/slides/slide2.xml"))

        let outline = try ext.outline(at: pptxURL)
        XCTAssertEqual(outline.sections.count, 1)
    }

    // MARK: - 7. PDF Real-World & Security Fidelity

    func testPDFWriterMultilineWinAnsiAndPureParser() throws {
        let bytes = PDFExtension.buildMinimalPDF(lines: ["Line A\nLine B", "Price: \u{20AC}100 \u{2014} caf\u{00E9}"], title: "Invoice \u{20AC}")
        let str = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(str.contains("/Encoding /WinAnsiEncoding"))
        XCTAssertTrue(str.contains("(Line A) Tj"))
        XCTAssertTrue(str.contains("T* (Line B) Tj"))
        // Euro sign (0x80 = \200) and e-acute (0xE9 = \351) encoded as WinAnsi octal escapes
        XCTAssertTrue(str.contains("\\200"))
        XCTAssertTrue(str.contains("\\351"))

        let extracted = PurePDFParser.extractPages(from: bytes)
        XCTAssertTrue(extracted.joined().contains("Line A"))
        XCTAssertTrue(extracted.joined().contains("Line B"))

        // PurePDFParser ToUnicode CMap (2-byte CID hex strings used by Stripe/Chromium/LibreOffice receipts)
        let cmapPDF = """
        %PDF-1.5
        1 0 obj
        << /Type /Font /Subtype /Type0 /ToUnicode 2 0 R >>
        endobj
        2 0 obj
        << /Length 140 >>
        stream
        /CIDInit /ProcSet findresource begin
        2 beginbfchar
        <0001> <20AC>
        <0002> <0034>
        endbfchar
        1 beginbfrange
        <0003> <0004> <0032>
        endbfrange
        end
        endstream
        endobj
        3 0 obj
        << /Type /Page /Resources << /Font << /F1 1 0 R >> >> /Contents 4 0 R >>
        endobj
        4 0 obj
        << /Length 40 >>
        stream
        BT /F1 11 Tf <0001000200030004> Tj ET
        endstream
        endobj
        %%EOF
        """
        let cmapPages = PurePDFParser.extractPages(from: Data(cmapPDF.utf8))
        XCTAssertTrue(cmapPages.joined().contains("\u{20AC}423"), "Expected decoded Euro receipt amount, got: \(cmapPages)")
    }

    #if canImport(PDFKit) && canImport(AppKit)
    func testPDFMergeContainmentAndRotatedRedaction() throws {
        let dir = try makeTempDir()
        let ws = dir.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)

        let ext = PDFExtension()
        let mainPDF = ws.appendingPathComponent("doc.pdf")
        let secretOutside = dir.appendingPathComponent("outside.pdf")
        try PDFExtension.buildMinimalPDF(lines: ["CONFIDENTIAL SECRET TOKEN", "Keep visible text"], title: "Doc").write(to: mainPDF)
        try PDFExtension.buildMinimalPDF(lines: ["Outside secret"], title: "Outside").write(to: secretOutside)

        // Merge must reject escaping allowedRoot
        XCTAssertThrowsError(try ext.planEdit(
            at: mainPDF,
            operations: [DocumentOperation(op: "merge", params: ["paths": .array([.string("../outside.pdf")])])],
            options: DocumentEditOptions(allowedRoot: ws)
        ))

        // Rotate 90 degrees + verify landscape render + verify redact_text removes term on rotated page
        let rotPlan = try ext.planEdit(
            at: mainPDF,
            operations: [DocumentOperation(op: "rotate_pages", params: ["pages": .array([.int(1)]), "degrees": .int(-90)])],
            options: DocumentEditOptions(allowedRoot: ws)
        )
        try rotPlan.proposedBytes.write(to: mainPDF)
        let docAfterRot = try XCTUnwrap(PDFDocument(url: mainPDF))
        XCTAssertEqual(docAfterRot.page(at: 0)?.rotation, 270)

        let rendered = try ext.render(at: mainPDF, target: DocumentRenderTarget(pages: [1], dpi: 72))
        XCTAssertEqual(rendered.count, 1)
        XCTAssertGreaterThan(rendered[0].width, rendered[0].height) // 270-deg rotated portrait -> landscape!

        let redactPlan = try ext.planEdit(
            at: mainPDF,
            operations: [DocumentOperation(op: "redact_text", params: ["terms": .array([.string("SECRET")])])],
            options: DocumentEditOptions(allowedRoot: ws)
        )
        try redactPlan.proposedBytes.write(to: mainPDF)
        let afterRead = try ext.read(at: mainPDF, request: DocumentReadRequest())
        XCTAssertFalse(afterRead.text.contains("SECRET"))
    }
    #endif
}
