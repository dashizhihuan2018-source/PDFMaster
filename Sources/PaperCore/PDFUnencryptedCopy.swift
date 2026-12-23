import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// Reads only the selected file on disk. It never changes the workspace or its permissions.
public struct PDFUnencryptedCopy: Sendable {
    public enum Failure: Error, Equatable, LocalizedError {
        case invalid, plain, changed, badInput, rejected, restricted, signed, verification, write, cancelled
        public var errorDescription: String? {
            switch self {
            case .invalid: return "无法读取 PDF 或文件超过 256 MB"
            case .plain: return "已是未加密的 PDF，已跳过"
            case .changed: return "原文件已更改，请重新选择"
            case .badInput: return "请提供非空的单行 PDF 密码"
            case .rejected: return "密码不正确或不支持此加密格式"
            case .restricted: return "此文件有权限限制，请使用所有者密码"
            case .signed: return "含签名字段，为保护签名已跳过"
            case .verification: return "未通过 PDF 完整性检查"
            case .write: return "无法保存副本，请检查文件夹权限与可用空间"
            case .cancelled: return "已取消"
            }
        }
    }

    public let url: URL
    public let fingerprint: String
    private static let limit = 256 * 1024 * 1024

    public init(_ url: URL, expectedSource: Data? = nil) throws {
        let bytes = try Self.read(url)
        if let expectedSource, bytes != expectedSource { throw Failure.changed }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let pdf = CGPDFDocument(provider) else { throw Failure.invalid }
        guard pdf.isEncrypted else { throw Failure.plain }
        self.url = url
        fingerprint = Self.digest(bytes)
    }

    private static func digest(_ bytes: Data) -> String {
        Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    private static func read(_ url: URL) throws -> Data {
        guard url.isFileURL,
              let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0, size <= limit,
              let bytes = try? Data(contentsOf: url), bytes.count == size else { throw Failure.invalid }
        return bytes
    }

    private struct Metadata: Decodable {
        struct Encryption: Decodable {
            let encrypted, ownerpasswordmatched, userpasswordmatched: Bool
            let capabilities: [String: Bool]
            var unrestricted: Bool {
                let required = ["accessibility", "extract", "modify", "modifyannotations", "modifyassembly",
                                "modifyforms", "modifyother", "printhigh", "printlow"]
                return required.allSatisfy { capabilities[$0] == true }
            }
        }
        let encrypt: Encryption
    }

    public func export(password: String, to folder: URL, qpdf: URL, cancellation: LocalToolCancellation) throws -> URL {
        guard !password.isEmpty, password.utf8.count <= 1024,
              !password.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else { throw Failure.badInput }
        guard !cancellation.isCancelled else { throw Failure.cancelled }
        guard folder.isFileURL else { throw Failure.write }
        let bytes = try Self.read(url)
        guard Self.digest(bytes) == fingerprint else { throw Failure.changed }
        let fm = FileManager.default
        let job = fm.temporaryDirectory.appendingPathComponent("PDFMaster-copy-" + UUID().uuidString)
        try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: job) }
        let input = job.appendingPathComponent("source.pdf")
        let output = job.appendingPathComponent("copy.pdf")
        try bytes.write(to: input, options: .withoutOverwriting)
        func run(_ args: [String], authenticating: Bool = true) throws -> Data {
            try Self.run(qpdf, args: args, password: authenticating ? password : nil,
                         output: output, cancellation: cancellation)
        }
        // Authenticate against the same immutable snapshot used for the copy.
        let auth = try JSONDecoder().decode(Metadata.self, from: run(["--json=2", "--json-key=encrypt", input.path])).encrypt
        guard auth.encrypted, auth.ownerpasswordmatched || auth.userpasswordmatched else { throw Failure.rejected }
        guard auth.ownerpasswordmatched || auth.unrestricted else { throw Failure.restricted }
        let count = try run(["--show-npages", input.path])
        guard let pages = Int(String(decoding: count, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...10000).contains(pages) else { throw Failure.verification }
        _ = try run(["--decrypt", input.path, output.path])
        guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.limit,
              let document = CGPDFDocument(output as CFURL), !document.isEncrypted,
              document.numberOfPages == pages else { throw Failure.verification }
        _ = try run(["--check", output.path], authenticating: false)
        do {
            _ = try OrganizeEngine(qpdf: qpdf, scratch: job).inspect(output, job: job, assembly: false,
                                                                    cancelled: { cancellation.isCancelled })
        } catch OrganizeError.signed { throw Failure.signed }
          catch OrganizeError.cancelled { throw Failure.cancelled }
          catch { throw Failure.verification }
        return try publish(output, in: folder, cancellation: cancellation)
    }

    private func publish(_ output: URL, in folder: URL, cancellation: LocalToolCancellation) throws -> URL {
        let fm = FileManager.default
        let staging = folder.appendingPathComponent(".pdfmaster-" + UUID().uuidString)
        do { try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { throw Failure.write }
        defer { try? fm.removeItem(at: staging) }
        let stage = staging.appendingPathComponent("copy.pdf")
        do {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
            try fm.copyItem(at: output, to: stage)
        } catch { throw Failure.write }
        var name = url.deletingPathExtension().lastPathComponent
        while name.utf8.count > 225 { name.removeLast() }
        let stem = name + "（已解密）"
        for index in 1...10000 {
            guard !cancellation.isCancelled else { throw Failure.cancelled }
            let suffix = index == 1 ? "" : " \(index)"
            let target = folder.appendingPathComponent(stem + suffix + ".pdf")
            // The kernel checks for existing files, including dangling symlinks, at commit time.
            if renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST else { throw Failure.write }
        }
        throw Failure.write
    }

    /// Only bounded status JSON and a page count go through stdout. Never persist
    /// encryption diagnostics, include secrets in argv, or inherit developer overrides.
    private static func run(_ binary: URL, args: [String], password: String?, output: URL,
                            cancellation: LocalToolCancellation) throws -> Data {
        guard !cancellation.isCancelled else { throw Failure.cancelled }
        let process = Process()
        process.executableURL = binary
        process.environment = ["LANG": "en_US.UTF-8"]
        process.standardError = FileHandle.nullDevice
        let results = Pipe()
        process.standardOutput = args[0] == "--check" ? FileHandle.nullDevice : results.fileHandleForWriting
        process.arguments = args
        if let password {
            let input = Pipe()
            // Fill and close before launch, so the writer cannot race an early child exit.
            try input.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
            try input.fileHandleForWriting.close()
            process.standardInput = input
            process.arguments = ["--password-file=-"] + args
        }
        try process.run()
        try? results.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + 120
        while process.isRunning {
            let size = (try? URL(fileURLWithPath: output.path).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if cancellation.isCancelled || ProcessInfo.processInfo.systemUptime > deadline || size > limit {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                throw cancellation.isCancelled ? Failure.cancelled : Failure.verification
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        guard !cancellation.isCancelled else { throw Failure.cancelled }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw args[0] == "--json=2" ? Failure.rejected : Failure.verification
        }
        return try results.fileHandleForReading.readToEnd() ?? Data()
    }
}
