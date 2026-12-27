// SPDX-License-Identifier: MIT
// BinzipEngine - error type shared by every codec and format.

import Foundation

public struct ArchiveError: Error, CustomStringConvertible, Equatable {
    public enum Code: Equatable, Sendable {
        case notArchive
        case unsupportedFormat
        case unsupportedMethod
        case unsupportedEncryption
        case corrupted
        case truncated
        case crcMismatch
        case passwordRequired
        case wrongPassword
        case io
        case unsafePath
        case cancelled
        case invalidArgument
        case missingVolume
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, _ message: String = "") {
        self.code = code
        self.message = message
    }

    public var description: String {
        let base: String
        switch code {
        case .notArchive: base = "Not an archive or unknown format"
        case .unsupportedFormat: base = "Unsupported archive format"
        case .unsupportedMethod: base = "Unsupported compression method"
        case .unsupportedEncryption: base = "Unsupported encryption method"
        case .corrupted: base = "The data is corrupted"
        case .truncated: base = "Unexpected end of data (archive is truncated)"
        case .crcMismatch: base = "CRC mismatch"
        case .passwordRequired: base = "A password is required"
        case .wrongPassword: base = "Wrong password"
        case .io: base = "I/O error"
        case .unsafePath: base = "Unsafe path blocked"
        case .cancelled: base = "Cancelled"
        case .invalidArgument: base = "Invalid argument"
        case .missingVolume: base = "A volume of the split archive is missing"
        }
        return message.isEmpty ? base : "\(base): \(message)"
    }

    static func corrupt(_ m: String) -> ArchiveError { ArchiveError(.corrupted, m) }
}
