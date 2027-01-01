import CryptoKit
import Foundation
import VisorKit

/// The Meta AI app's own client tokens, which Meta's login and pairing calls ask for. They are not in this
/// repository: like setup.sh, this takes them once out of Visor's public release APK.
enum AppTokens {
    static let source = URL(string: "https://github.com/macedonga/visor/releases/download/v1.4.8/visor-1.4.8.apk")!
    static let sha256 = "bc9df5a6e61d3d36575f354a7e233701aa3049316360183f1de0bde00dcf0bb1"

    static func fetch() async throws -> MetaAppTokens {
        let (file, response) = try await URLSession.shared.download(from: source)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let digest = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw Problem.other(L("The downloaded file is not the expected one, so it was not used.")) }
        return try read(apk: file)
    }

    /// The tokens are plain strings in the app's code: "HW|<app id>|<secret>" and "AR|<app id>|<secret>".
    static func read(apk: URL) throws -> MetaAppTokens {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-p", apk.path, "classes*.dex"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let code = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let hw = token("HW|", in: code), let ar = token("AR|", in: code) else { throw Problem.other(L("The keys of the Meta AI app were not found in the downloaded file.")) }
        return MetaAppTokens(hw: hw, ar: ar)
    }

    private static func token(_ mark: String, in code: Data) -> String? {
        var from = code.startIndex
        while let hit = code.range(of: Data(mark.utf8), in: from ..< code.endIndex) {
            let tail = String(decoding: code[hit.lowerBound ..< min(hit.lowerBound + 160, code.endIndex)], as: UTF8.self)
            if let r = tail.range(of: "^[A-Z]+\\|[0-9]+\\|[A-Za-z0-9_-]+", options: .regularExpression) { return String(tail[r]) }
            from = hit.upperBound
        }
        return nil
    }
}
