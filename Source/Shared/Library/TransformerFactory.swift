#if canImport(UIKit)
import UIKit
#endif

import Foundation
import CommonCrypto // Faster for SHA-1 hashing than CryptoKit (maybe)

public class TransformerFactory {
    public static func forData() -> Transformer<Data> {
        let toData: (Data) throws -> Data = { $0 }
        
        let fromData: (Data) throws -> Data = { $0 }
        
        return Transformer<Data>(toData: toData, fromData: fromData)
    }
    
    public static func forImage() -> Transformer<Image> {
        let toData: (Image) throws -> Data = { image in
            return try image.cache_toData().unwrapOrThrow(error: StorageError.transformerFail)
        }
        
        let fromData: (Data) throws -> Image = { data in
            return try Image(data: data).unwrapOrThrow(error: StorageError.transformerFail)
        }
        
        return Transformer<Image>(toData: toData, fromData: fromData)
    }
    
    public static func forCodable<U: Codable>(ofType: U.Type) -> Transformer<U> {
        let toData: (U) throws -> Data = { object in
            let wrapper = TypeWrapper<U>(object: object)
            let encoder = JSONEncoder()
            return try encoder.encode(wrapper)
        }
        
        let fromData: (Data) throws -> U = { data in
            let decoder = JSONDecoder()
            return try decoder.decode(TypeWrapper<U>.self, from: data).object
        }
        
        return Transformer<U>(toData: toData, fromData: fromData)
    }
    
    /// Single-pass memory-mapped SHA-1 check, then decode.
    /// - `expectedChecksum`: SHA-1 hash of file
    /// - `toData`: custom serializer to Data (e.g. `cache.toCustomBinaryData()`)
    /// - `fromData`: fallback if `fromFile` not used
    public static func forMemoryMappedFileWithChecksum<T>(
        expectedChecksum: String,
        toData: @escaping (T) throws -> Data,
        fromData: @escaping (Data) throws -> T
    ) -> Transformer<T> {
        let expectedChecksum = expectedChecksum.lowercased()
        let verifyAndDecode: (Data) throws -> T = { data in
            let actualHex = sha1Checksum(for: data)
            guard actualHex == expectedChecksum else {
                print("TransformerFactory.forMemoryMappedFileWithChecksum: SHA-1 mismatch. Expected \(expectedChecksum), got \(actualHex)")
                throw NSError(domain: "TransformerFactory", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "SHA-1 mismatch. Expected \(expectedChecksum), got \(actualHex)"
                ])
            }
            return try fromData(data)
        }
        return Transformer<T>(
            toData: { object in
                try toData(object)
            },
            fromData: verifyAndDecode,
            fromFile: { fileURL in
                // Map the file once so the checksum verifies the exact bytes passed to fromData.
                let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                return try verifyAndDecode(data)
            }
        )
    }
}

/// Computes the SHA-1 checksum for in-memory or memory-mapped data in CC_LONG-safe chunks.
fileprivate func sha1Checksum(for data: Data) -> String {
    var context = CC_SHA1_CTX()
    CC_SHA1_Init(&context)

    if !data.isEmpty {
        let maxChunkSize = 64 * 1024 * 1024
        data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let chunkSize = min(maxChunkSize, buffer.count - offset)
                _ = CC_SHA1_Update(&context, baseAddress.advanced(by: offset), CC_LONG(chunkSize))
                offset += chunkSize
            }
        }
    }

    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    CC_SHA1_Final(&digest, &context)

    return digest.map { String(format: "%02x", $0) }.joined()
}
