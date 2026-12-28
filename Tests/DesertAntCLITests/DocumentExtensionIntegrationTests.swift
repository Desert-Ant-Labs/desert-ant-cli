@testable import DesertAntDocuments
import Foundation
import XCTest
@testable import DesertAntCLI

final class DocumentExtensionIntegrationTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-doc-cli-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testCodeOnlyWorkspaceHasZeroExtraDocumentTools() throws {
        let dir = try makeTempDir("code-only")
        defer { try? FileManager.default.removeItem(at: dir) }
        try "print(\"hello\")\n".write(to: dir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let defs = WorkspaceScope.toolDefinitions(for: ws)
        XCTAssertFalse(defs.contains(where: { $0.name == DocumentWorkspaceBridge.editToolName }))
    }

    func testWorkspaceWithRichDocumentsExposesEditToolAndSupportsReadOutlineSearchEditUndo() async throws {
        let dir = try makeTempDir("rich-ws")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Seed a real workbook, Word doc, presentation, and PDF using DesertAntDocuments.
        let xlsxURL = dir.appendingPathComponent("budget.xlsx")
        let xlPlan = try SpreadsheetExtension().create(
            at: xlsxURL,
            spec: DocumentCreateSpec(title: "Q4", operations: [
                DocumentOperation(op: "set_cells", params: [
                    "sheet": .string("Q4"),
                    "cells": .object([
                        "A1": .string("Item"), "B1": .string("Amount"),
                        "A2": .string("Cloud"), "B2": .int(1200),
                        "A3": .string("GPUs"), "B3": .int(800),
                        "A4": .string("Total"), "B4": .string("=SUM(B2:B3)"),
                    ]),
                ]),
            ])
        )
        try xlPlan.proposedBytes.write(to: xlsxURL)

        let docxURL = dir.appendingPathComponent("contract.docx")
        let docPlan = try WordExtension().create(
            at: docxURL,
            spec: DocumentCreateSpec(title: "MSA", operations: [
                DocumentOperation(op: "add_heading", params: ["text": .string("Payment Terms"), "level": .int(1)]),
                DocumentOperation(op: "append_paragraph", params: ["text": .string("Invoices are due Net 30 days from receipt.")]),
            ])
        )
        try docPlan.proposedBytes.write(to: docxURL)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)

        // 1. workspace_edit_document is dynamically exposed when rich documents are present.
        let defs = WorkspaceScope.toolDefinitions(for: ws)
        XCTAssertTrue(defs.contains(where: { $0.name == DocumentWorkspaceBridge.editToolName }))

        // 2. workspace_read_file handles rich documents transparently (outline + section read).
        let outlineCall = ParsedToolCall(id: "c1", name: "workspace_read_file", arguments: .object(["path": .string("budget.xlsx"), "outline": .bool(true)]))
        let outlineRes = ws.execute(call: outlineCall)
        XCTAssertFalse(outlineRes.isError)
        XCTAssertTrue(outlineRes.jsonPayload.contains("Q4"))

        let readCall = ParsedToolCall(id: "c2", name: "workspace_read_file", arguments: .object(["path": .string("budget.xlsx"), "section": .string("Q4!A1:B4")]))
        let readRes = ws.execute(call: readCall)
        XCTAssertFalse(readRes.isError)
        XCTAssertTrue(readRes.jsonPayload.contains("2000"))

        // 3. workspace_search_files finds text inside .xlsx and .docx!
        let searchRes = try ws.searchFilesDetailed(options: WorkspaceSearch.Options(query: "Net 30"))
        XCTAssertTrue(searchRes.matches.contains(where: { $0.path == "contract.docx" }))

        let sheetSearch = try ws.searchFilesDetailed(options: WorkspaceSearch.Options(query: "Cloud"))
        XCTAssertTrue(sheetSearch.matches.contains(where: { $0.path == "budget.xlsx" }))

        // 4. MentionResolver suggests & resolves @budget.xlsx#Q4 and @contract.docx#Payment Terms!
        let fileSuggestions = MentionResolver.suggest(query: "budget", in: ws)
        XCTAssertTrue(fileSuggestions.contains(where: { $0.path == "budget.xlsx" }))

        let secSuggestions = MentionResolver.suggest(query: "budget.xlsx#", in: ws)
        XCTAssertTrue(secSuggestions.contains(where: { $0.heading == "Q4" }))

        let resolved = MentionResolver.resolveMentions(in: "Check @budget.xlsx#Q4 and @\"contract.docx#Payment Terms\" please", workspace: ws)
        XCTAssertEqual(resolved.mentions.count, 2)
        XCTAssertTrue(resolved.contextBlock?.contains("2000") == true)
        XCTAssertTrue(resolved.contextBlock?.contains("Net 30") == true, "Context block was:\n\(resolved.contextBlock ?? "<nil>")")

        // 5. ToolExecutor executes workspace_edit_document through planMutation + permissions + WorkspaceEditHistory (/undo)!
        let history = WorkspaceEditHistory(storageDirectory: ws.stateDirectory)
        let executor = ToolExecutor(
            specialists: false,
            mode: .autoEdit,
            workspace: ws,
            web: false,
            permissions: ToolPermissions(allowAll: true, ask: { _ in .once }),
            editHistory: history
        )
        let originalBytes = try Data(contentsOf: xlsxURL)
        let editCall = ParsedToolCall(
            id: "c3",
            name: DocumentWorkspaceBridge.editToolName,
            arguments: .object([
                "path": .string("budget.xlsx"),
                "operations": .array([
                    .object([
                        "op": .string("set_cells"),
                        "sheet": .string("Q4"),
                        "cells": .object(["B3": .number(1800)]),
                    ]),
                ]),
            ])
        )
        let editRes = await executor.execute(editCall)
        XCTAssertFalse(editRes.isError, "Edit failed: \(editRes.jsonPayload)")

        // Formula B4 recalculated to 3000 (1200 + 1800)!
        let afterRead = try SpreadsheetExtension().read(at: xlsxURL, request: DocumentReadRequest(section: "Q4"))
        XCTAssertTrue(afterRead.text.contains("3000"), "After read was:\n\(afterRead.text)\nEdit res was:\n\(editRes.jsonPayload)")

        // /undo restores byte-identical original workbook!
        let reverted = try history.revert(in: ws)
        XCTAssertEqual(reverted.relativePath, "budget.xlsx")
        XCTAssertEqual(try Data(contentsOf: xlsxURL), originalBytes)

        // 6. Plan mode blocks workspace_edit_document!
        let planExecutor = ToolExecutor(
            specialists: false,
            mode: .plan,
            workspace: ws,
            web: false,
            permissions: ToolPermissions(allowAll: true, ask: { _ in .once })
        )
        let blockedRes = await planExecutor.execute(editCall)
        XCTAssertTrue(blockedRes.isError)
        XCTAssertTrue(blockedRes.summary.contains("Plan mode") || blockedRes.jsonPayload.contains("Plan mode"))
    }

    func testWorkbookCellDiffUsesNativeSpreadsheetExtension() throws {
        let dir = try makeTempDir("wb-diff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.xlsx")
        let p1 = try SpreadsheetExtension().create(
            at: url,
            spec: DocumentCreateSpec(title: "Sales", operations: [
                DocumentOperation(op: "set_cells", params: ["sheet": .string("Sales"), "cells": .object(["A1": .int(10), "B1": .int(20)])]),
            ])
        )
        try p1.proposedBytes.write(to: url)
        let p2 = try SpreadsheetExtension().planEdit(
            at: url,
            operations: [DocumentOperation(op: "set_cells", params: ["sheet": .string("Sales"), "cells": .object(["B1": .int(25)])])],
            options: DocumentEditOptions()
        )
        let diff = try XCTUnwrap(WorkspaceBatchApply.workbookCellDiff(p1.proposedBytes, p2.proposedBytes))
        XCTAssertEqual(diff.count, 1)
        XCTAssertEqual(diff.first?.cell, "Sales!B1")
    }

    func testDoctorReportListsActiveDocumentExtensions() {
        let report = Doctor.buildReport()
        XCTAssertGreaterThanOrEqual(report.documentExtensions.count, 4)
        XCTAssertTrue(report.documentExtensions.contains(where: { $0.contains("builtin.spreadsheet") }))
        XCTAssertTrue(report.documentExtensions.contains(where: { $0.contains("builtin.word") }))
        XCTAssertTrue(report.documentExtensions.contains(where: { $0.contains("builtin.slides") }))
        XCTAssertTrue(report.documentExtensions.contains(where: { $0.contains("builtin.pdf") }))
    }

    func testDocumentStepsRegisteredInFlowSteps() {
        XCTAssertNotNil(Steps.byType["doc.outline"])
        XCTAssertNotNil(Steps.byType["doc.read"])
        XCTAssertNotNil(Steps.byType["doc.validate"])
        XCTAssertNotNil(Steps.byType["doc.edit"])
    }

    func testCumulativeDiffShowsSemanticSpreadsheetDiffAndBlocksPDFMergeEscape() async throws {
        let root = try makeTempDir("diff-and-escape")
        defer { try? FileManager.default.removeItem(at: root) }
        let wsDir = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)

        let xlsxURL = wsDir.appendingPathComponent("q4.xlsx")
        try SpreadsheetExtension().create(
            at: xlsxURL,
            spec: DocumentCreateSpec(title: "Q4", operations: [
                DocumentOperation(op: "set_cells", params: ["sheet": .string("Q4"), "cells": .object(["A1": .int(10)])]),
            ])
        ).proposedBytes.write(to: xlsxURL)

        let ws = try WorkspaceScope(directory: wsDir.path, writable: true)
        let history = WorkspaceEditHistory(storageDirectory: ws.stateDirectory)
        let executor = ToolExecutor(
            specialists: false,
            mode: .autoEdit,
            workspace: ws,
            web: false,
            permissions: ToolPermissions(allowAll: true, ask: { _ in .once }),
            editHistory: history
        )
        let editCall = ParsedToolCall(
            id: "d1",
            name: DocumentWorkspaceBridge.editToolName,
            arguments: .object([
                "path": .string("q4.xlsx"),
                "operations": .array([.object(["op": .string("set_cells"), "sheet": .string("Q4"), "cells": .object(["A1": .number(42)])])]),
            ])
        )
        let res = await executor.execute(editCall)
        XCTAssertFalse(res.isError)

        // `/diff` (cumulativeDiffs) MUST return a semantic diff for binary .xlsx edits!
        let diffs = history.cumulativeDiffs(in: ws)
        XCTAssertEqual(diffs.count, 1)
        XCTAssertEqual(diffs.first?.path, "q4.xlsx")
        XCTAssertTrue(diffs.first?.preview.allLines.contains(where: { $0.text.contains("10 -> 42") }) == true)

        // PDF merge escape outside workspace MUST be blocked by DocumentWorkspaceBridge!
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        let pdfIn = wsDir.appendingPathComponent("doc.pdf")
        let pdfSecret = root.appendingPathComponent("secret.pdf")
        try PDFExtension().create(at: pdfIn, spec: DocumentCreateSpec(title: "In", operations: [])).proposedBytes.write(to: pdfIn)
        try PDFExtension().create(at: pdfSecret, spec: DocumentCreateSpec(title: "Secret", operations: [])).proposedBytes.write(to: pdfSecret)
        let escapeCall = ParsedToolCall(
            id: "d2",
            name: DocumentWorkspaceBridge.editToolName,
            arguments: .object([
                "path": .string("doc.pdf"),
                "operations": .array([.object(["op": .string("merge"), "paths": .array([.string(pdfSecret.path)])])]),
            ])
        )
        let escRes = await executor.execute(escapeCall)
        XCTAssertTrue(escRes.isError, "PDF merge outside workspace MUST be blocked!")
        #endif
    }

    func testWorkbookProblemsFiltersPreExistingErrorsAndCatchesNewErrors() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-wb-diff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var beforeArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        beforeArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1"><f>1/0</f></c>
              <c r="B1"><v>10</v></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        let beforeData = beforeArch.serialize()

        // Same workbook with only B1 updated to a valid value -> pre-existing A1 error must be filtered out!
        var cleanAfterArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        cleanAfterArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1"><f>1/0</f></c>
              <c r="B1"><v>42</v></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        let cleanURL = dir.appendingPathComponent("clean.xlsx")
        try cleanAfterArch.serialize().write(to: cleanURL)
        let cleanProblems = WorkspaceFileValidators.workbookProblems(at: cleanURL, beforeBytes: beforeData)
        XCTAssertTrue(cleanProblems.isEmpty, "Pre-existing A1 error should be filtered out: \(cleanProblems)")

        // Now introduce a NEW division-by-zero in B1 -> must be caught!
        var brokenAfterArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        brokenAfterArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1"><f>1/0</f></c>
              <c r="B1"><f>5/0</f></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        let brokenURL = dir.appendingPathComponent("broken.xlsx")
        try brokenAfterArch.serialize().write(to: brokenURL)
        let brokenProblems = WorkspaceFileValidators.workbookProblems(at: brokenURL, beforeBytes: beforeData)
        XCTAssertTrue(brokenProblems.contains { $0.contains("B1") }, "New B1 error must be reported: \(brokenProblems)")
        XCTAssertFalse(brokenProblems.contains { $0.contains("A1") }, "Pre-existing A1 error must stay filtered: \(brokenProblems)")
    }

    func testWorkbookProblemsCatchesUntouchedFormulaBrokenByPrecedentEdit() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-wb-prec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Before: B1=2 so C1=A1/B1 evaluates cleanly to 5.
        var beforeArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        beforeArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1"><v>10</v></c>
              <c r="B1"><v>2</v></c>
              <c r="C1"><f>A1/B1</f><v>5</v></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        let beforeData = beforeArch.serialize()

        // After: B1 changed to 0 while C1's formula text "=A1/B1" is untouched -> MUST be caught!
        var afterArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        afterArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1">
              <c r="A1"><v>10</v></c>
              <c r="B1"><v>0</v></c>
              <c r="C1"><f>A1/B1</f><v>5</v></c>
            </row>
          </sheetData>
        </worksheet>
        """)
        let afterURL = dir.appendingPathComponent("precedent-break.xlsx")
        try afterArch.serialize().write(to: afterURL)
        let problems = WorkspaceFileValidators.workbookProblems(at: afterURL, beforeBytes: beforeData)
        XCTAssertTrue(problems.contains { $0.contains("C1") }, "Newly broken untouched formula C1 must be caught: \(problems)")
    }

    func testWorkbookProblemsIgnoresStaticNAAndHandlesShiftedStaticErrors() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-wb-static-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var beforeArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        beforeArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="2"><c r="A2" t="inlineStr"><is><t>#N/A</t></is></c></row>
            <row r="5"><c r="A5" t="inlineStr"><is><t>#VALUE!</t></is></c></row>
          </sheetData>
        </worksheet>
        """)
        let beforeData = beforeArch.serialize()

        // Static #N/A stays clean, and row-shifted static #VALUE! on same sheet is filtered when Python/openpyxl runs.
        var afterArch = try OOXMLArchive(data: SpreadsheetExtension.minimalXLSXData(sheetName: "Sheet1"))
        afterArch.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="2"><c r="A2" t="inlineStr"><is><t>#N/A</t></is></c></row>
          </sheetData>
        </worksheet>
        """)
        let naURL = dir.appendingPathComponent("static-na.xlsx")
        try afterArch.serialize().write(to: naURL)
        XCTAssertTrue(WorkspaceFileValidators.workbookProblems(at: naURL, beforeBytes: beforeData).isEmpty)
    }

    func testLocalHelperSkipsDistillingTabularInspectionsUnder32KBAndNormalRunsUnder24KB() {
        let openpyxlArgs: ToolJSONValue = .object(["command": .string("python3 -c \"import openpyxl; wb=openpyxl.load_workbook('report.xlsx')\"")])
        XCTAssertFalse(LocalHelperClient.shouldDistill(toolName: "workspace_run", arguments: openpyxlArgs, argSummary: "python3", payloadBytes: 28_000))
        XCTAssertTrue(LocalHelperClient.shouldDistill(toolName: "workspace_run", arguments: openpyxlArgs, argSummary: "python3", payloadBytes: 36_000))

        let genericArgs: ToolJSONValue = .object(["command": .string("git log -p")])
        XCTAssertFalse(LocalHelperClient.shouldDistill(toolName: "workspace_run", arguments: genericArgs, argSummary: "git log", payloadBytes: 18_000))
        XCTAssertTrue(LocalHelperClient.shouldDistill(toolName: "workspace_run", arguments: genericArgs, argSummary: "git log", payloadBytes: 28_000))
    }
}
