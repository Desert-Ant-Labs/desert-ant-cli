import Foundation
import XCTest
#if canImport(PDFKit)
import PDFKit
#endif
@testable import DesertAntDocuments

final class PurePDFEditorTests: XCTestCase {
    private func optionalFixturePath(_ fileName: String) throws -> String {
        guard let dir = ProcessInfo.processInfo.environment["DESERTANT_PUBLIC_DOCS_DIR"], !dir.isEmpty else {
            throw XCTSkip("Set DESERTANT_PUBLIC_DOCS_DIR to run optional external PDF corpus tests")
        }
        let path = (dir as NSString).appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Optional PDF fixture \(fileName) not present")
        }
        return path
    }

    func testSyntheticPDFExtractRotateAndRedactCrossPlatform() throws {
        let ext = PDFExtension()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pure_pdf_test_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let createPlan = try ext.create(at: tmp, spec: DocumentCreateSpec(
            title: "Synthetic Cross-Platform PDF",
            operations: [
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Confidential token ALPHA-9981.")]),
                DocumentOperation(op: "add_paragraph", params: ["text": .string("Retained closing remarks.")]),
            ]
        ))
        try createPlan.proposedBytes.write(to: tmp)

        let editPlan = try ext.planEditCrossPlatform(
            at: tmp,
            beforeData: createPlan.proposedBytes,
            operations: [
                DocumentOperation(op: "rotate_pages", params: ["pages": .array([.int(1)]), "degrees": .int(90)]),
                DocumentOperation(op: "redact_text", params: ["terms": .array([.string("ALPHA-9981")])]),
            ],
            options: DocumentEditOptions()
        )

        // Verify redacted term is physically absent from both pure-Swift text extraction and raw PDF bytes.
        let pureExtracted = PurePDFParser.extractPages(from: editPlan.proposedBytes).joined(separator: "\n")
        XCTAssertFalse(pureExtracted.contains("ALPHA-9981"), "Redacted token must not survive in PurePDFParser extraction")
        XCTAssertTrue(pureExtracted.contains("closing remarks"), "Untouched text must remain in PurePDFParser extraction")
        let rawBytesText = String(decoding: editPlan.proposedBytes, as: UTF8.self)
        XCTAssertFalse(rawBytesText.contains("ALPHA-9981"), "Redacted token must be physically purged from PDF bytes")

        #if canImport(PDFKit)
        let doc = PDFDocument(data: editPlan.proposedBytes)
        XCTAssertNotNil(doc, "PDFKit must open edited PDF cleanly")
        XCTAssertEqual(doc?.pageCount, 1)
        XCTAssertEqual(doc?.page(at: 0)?.rotation, 90)
        let fullText = (0..<(doc?.pageCount ?? 0)).map { doc?.page(at: $0)?.string ?? "" }.joined(separator: "\n")
        XCTAssertFalse(fullText.contains("ALPHA-9981"), "Redacted token must not remain in page text")
        XCTAssertTrue(fullText.contains("closing remarks"), "Untouched text must remain")
        #else
        XCTAssertGreaterThan(editPlan.proposedBytes.count, 100)
        #endif
    }

    func testOptionalAcroFormFillAndReadBackCrossPlatform() throws {
        let srcPath = try optionalFixturePath("eu_financial_id_form.pdf")
        let origData = try Data(contentsOf: URL(fileURLWithPath: srcPath))
        let beforeFields = PurePDFEditor.extractFormFields(from: origData)
        XCTAssertGreaterThanOrEqual(beforeFields.count, 30)
        let names = Set(beforeFields.map(\.name))
        XCTAssertTrue(names.contains("First name"))
        XCTAssertTrue(names.contains("Family name"))
        XCTAssertTrue(names.contains("Business name"))
        XCTAssertTrue(names.contains("IBANBank account number"))
        XCTAssertTrue(names.contains("Check Box ID"))

        let ext = PDFExtension()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fin_form_test_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try origData.write(to: tmp)

        let plan = try ext.planEditCrossPlatform(
            at: tmp,
            beforeData: origData,
            operations: [
                DocumentOperation(op: "fill_form", params: [
                    "fields": .object([
                        "First name": .string("ÉLÉNA"),
                        "Family name": .string("VAN DER BERG"),
                        "City": .string("MÜNCHEN"),
                        "Email": .string("elena@example.eu"),
                        "IBANBank account number": .string("NL91ABNA0417164300"),
                        "Business name": .string("NORTH SEA LABS BV"),
                        "Check Box ID": .bool(true),
                    ])
                ])
            ],
            options: DocumentEditOptions()
        )

        let afterFields = Dictionary(uniqueKeysWithValues: PurePDFEditor.extractFormFields(from: plan.proposedBytes).map { ($0.name, $0.value) })
        XCTAssertEqual(afterFields["First name"], "ÉLÉNA")
        XCTAssertEqual(afterFields["Family name"], "VAN DER BERG")
        XCTAssertEqual(afterFields["City"], "MÜNCHEN")
        XCTAssertEqual(afterFields["Email"], "elena@example.eu")
        XCTAssertEqual(afterFields["IBANBank account number"], "NL91ABNA0417164300")
        XCTAssertEqual(afterFields["Business name"], "NORTH SEA LABS BV")
        XCTAssertNotEqual(afterFields["Check Box ID"], "")
        XCTAssertNotEqual(afterFields["Check Box ID"], "Off")
    }

    func testOptionalCharterExtractRotateAndRedactCrossPlatform() throws {
        let srcPath = try optionalFixturePath("eu_charter_fundamental_rights.pdf")
        let origData = try Data(contentsOf: URL(fileURLWithPath: srcPath))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("charter_test_\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try origData.write(to: tmp)

        let ext = PDFExtension()
        let plan = try ext.planEditCrossPlatform(
            at: tmp,
            beforeData: origData,
            operations: [
                DocumentOperation(op: "extract_pages", params: ["pages": .array([.int(6), .int(7), .int(8)])]),
                DocumentOperation(op: "rotate_pages", params: ["pages": .array([.int(2)]), "degrees": .int(90)]),
                DocumentOperation(op: "redact_text", params: ["terms": .array([.string("personal data"), .string("communications")])]),
            ],
            options: DocumentEditOptions()
        )

        #if canImport(PDFKit)
        let doc = PDFDocument(data: plan.proposedBytes)
        XCTAssertNotNil(doc)
        XCTAssertEqual(doc?.pageCount, 3)
        XCTAssertEqual(doc?.page(at: 1)?.rotation, 90)
        let fullText = (0..<(doc?.pageCount ?? 0)).map { doc?.page(at: $0)?.string ?? "" }.joined(separator: "\n")
        XCTAssertFalse(fullText.lowercased().contains("personal data"))
        XCTAssertFalse(fullText.lowercased().contains("communications"))
        XCTAssertTrue(fullText.lowercased().contains("article"))
        #endif
    }
}
