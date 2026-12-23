import Foundation
import PDFKit
import XCTest
@testable import PaperCore

final class PDFUnencryptedCopyTests: XCTestCase {
    private var folder: URL!
    private var qpdf: URL!
    private let user = "sample-access"
    private let owner = "sample-owner"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        qpdf = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["PDFMASTER_TEST_QPDF"]))
    }

    override func tearDownWithError() throws {
        if let folder { try FileManager.default.removeItem(at: folder) }
    }

    // These are disposable synthetic fixture values, never user credentials.
    private func sample(restricted: Bool = false, signed: Bool = false, reader: String? = nil) throws -> URL {
        let plain = folder.appendingPathComponent("plain.pdf")
        let url = folder.appendingPathComponent("测试 文档.pdf")
        let stream = "BT /F1 12 Tf 20 20 Td (Sample) Tj ET\n"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Annots [7 0 R] /Resources << /Font << /F1 5 0 R >> >> /Contents 6 0 R >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 500 600] /Rotate 90 /Resources << >> >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)endstream",
            "<< /Type /Annot /Subtype /Text /Rect [20 30 40 50] /Contents (memo) \(signed ? "/FT /Sig /ByteRange [0 1 2 3]" : "") >>"
        ]
        var pdf = "%PDF-1.7\n", xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for (i, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        pdf += xref + "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(pdf.utf8.count)\n%%EOF\n"
        try Data(pdf.utf8).write(to: plain)
        let task = Process()
        task.executableURL = qpdf
        task.arguments = [plain.path, "--encrypt", reader ?? user, owner, "256"]
            + (restricted ? ["--extract=n"] : []) + ["--", url.path]
        try task.run()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        return url
    }

    private func export(_ file: PDFUnencryptedCopy, _ value: String, flag: LocalToolCancellation = .init()) throws -> URL {
        try file.export(password: value, to: folder, qpdf: qpdf, cancellation: flag)
    }

    func testAuthorizedCopyPreservesOriginalGeometryTextAndNotesAndNeverOverwrites() throws {
        let url = try sample()
        let before = try Data(contentsOf: url)
        let file = try PDFUnencryptedCopy(url)
        let first = try export(file, user)
        XCTAssertEqual(first.lastPathComponent, "测试 文档（已解密）.pdf")
        let copy = try XCTUnwrap(PDFDocument(url: first))
        XCTAssertFalse(copy.isEncrypted)
        XCTAssertFalse(copy.isLocked)
        XCTAssertEqual(copy.pageCount, 2)
        XCTAssertEqual(copy.page(at: 1)?.rotation, 90)
        XCTAssertTrue(copy.page(at: 0)?.string?.contains("Sample") == true)
        XCTAssertEqual(copy.page(at: 0)?.annotations.first?.contents, "memo")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let sentinel = Data("existing".utf8)
        try sentinel.write(to: first)
        let second = try export(file, owner)
        XCTAssertEqual(second.lastPathComponent, "测试 文档（已解密） 2.pdf")
        XCTAssertEqual(try Data(contentsOf: first), sentinel)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: url)).isLocked)
    }

    func testWrongMissingAndMultilinePasswordAndCancellationProduceNoCopies() throws {
        let file = try PDFUnencryptedCopy(sample())
        for input in ["", user + "\n", "wrong", user + "\0"] {
            XCTAssertThrowsError(try export(file, input)) { error in
                XCTAssertEqual(error as? PDFUnencryptedCopy.Failure, input == "wrong" ? .rejected : .badInput)
            }
        }
        let flag = LocalToolCancellation()
        flag.cancel()
        XCTAssertThrowsError(try export(file, owner, flag: flag)) {
            XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .cancelled)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testRestrictedNeedsOwner() throws {
        let file = try PDFUnencryptedCopy(sample(restricted: true))
        XCTAssertThrowsError(try export(file, user)) { XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .restricted) }
        XCTAssertFalse(try XCTUnwrap(PDFDocument(url: export(file, owner))).isEncrypted)
    }

    func testPermissionOnlyStillNeedsCorrectOwner() throws {
        let file = try PDFUnencryptedCopy(sample(restricted: true, reader: ""))
        XCTAssertThrowsError(try export(file, "unrelated"))
        XCTAssertFalse(try XCTUnwrap(PDFDocument(url: export(file, owner))).isEncrypted)
    }

    func testPlainMalformedReplacedAndSignedAreSkipped() throws {
        let file = try PDFUnencryptedCopy(sample(signed: true))
        XCTAssertThrowsError(try export(file, owner)) { XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .signed) }
        XCTAssertThrowsError(try PDFUnencryptedCopy(folder.appendingPathComponent("plain.pdf"))) {
            XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .plain)
        }
        try Data("bad".utf8).write(to: file.url)
        XCTAssertThrowsError(try export(file, owner)) { XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .changed) }
        XCTAssertThrowsError(try PDFUnencryptedCopy(file.url)) { XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .invalid) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testCustomDestinationRejectsUnwritableTargetAndSkipsSymlink() throws {
        let file = try PDFUnencryptedCopy(sample())
        let output = folder.appendingPathComponent("out")
        XCTAssertThrowsError(try file.export(password: owner, to: output, qpdf: qpdf, cancellation: .init())) {
            XCTAssertEqual($0 as? PDFUnencryptedCopy.Failure, .write)
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let alias = output.appendingPathComponent("测试 文档（已解密）.pdf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file.url)
        let result = try file.export(password: owner, to: output, qpdf: qpdf, cancellation: .init())
        XCTAssertEqual(result.lastPathComponent, "测试 文档（已解密） 2.pdf")
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: alias)).isLocked)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).count, 2)
    }

    func testNonASCIIAndSpacesAreNotTrimmed() throws {
        let value = " 密码 🐱 "
        let file = try PDFUnencryptedCopy(sample(reader: value))
        XCTAssertFalse(try XCTUnwrap(PDFDocument(url: export(file, value))).isEncrypted)
    }

    @MainActor func testRoundTripWithPDFMasterPasswordProtection() throws {
        let workspace = PDFWorkspace()
        try workspace.createBlank()
        let url = folder.appendingPathComponent("protected.pdf")
        try workspace.saveEncryptedCopy(to: url, userPassword: user, ownerPassword: owner)
        let file = try PDFUnencryptedCopy(url)
        XCTAssertFalse(try XCTUnwrap(PDFDocument(url: export(file, owner))).isEncrypted)
    }
}
