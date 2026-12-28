import Foundation
import Security

enum Pan115Wire {
    private static let table: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
    ]
    private static let longKey: [UInt8] = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46]
    private static let modulus = "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021"
        + "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633"
        + "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1"
        + "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"

    static func randomKey() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CloudError.requestFailed("无法生成 115 请求随机数。")
        }
        return Data(bytes)
    }

    static func publicKey() throws -> SecKey {
        var bytes = [UInt8]()
        var index = modulus.startIndex
        while index < modulus.endIndex {
            let end = modulus.index(index, offsetBy: 2)
            guard let byte = UInt8(modulus[index..<end], radix: 16) else { throw CloudError.invalidResponse }
            bytes.append(byte)
            index = end
        }
        let integer = Data([0x02, 0x81, 0x81, 0x00] + bytes + [0x02, 0x03, 0x01, 0x00, 0x01])
        let der = Data([0x30, 0x81, UInt8(integer.count)]) + integer
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                           kSecAttrKeyClass: kSecAttrKeyClassPublic,
                                           kSecAttrKeySizeInBits: 1024]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error) else {
            throw error?.takeRetainedValue() ?? CloudError.invalidResponse as Error
        }
        return key
    }

    private static func derived(_ seed: [UInt8], length: Int) -> [UInt8] {
        (0..<length).map { index in
            (seed[index] &+ table[length * index]) ^ table[length * (length - 1 - index)]
        }
    }

    private static func xor(_ data: inout [UInt8], key: [UInt8]) {
        let prefix = data.count % 4
        for index in data.indices {
            let offset = index < prefix ? index : index - prefix
            data[index] ^= key[offset % key.count]
        }
    }

    static func encode(_ payload: Data, key: Data, publicKey: SecKey) throws -> String {
        guard key.count == 16, SecKeyGetBlockSize(publicKey) == 128 else { throw CloudError.invalidResponse }
        var body = Array(payload)
        xor(&body, key: derived(Array(key), length: 4))
        body.reverse()
        xor(&body, key: longKey)
        let input = key + Data(body)
        var result = Data()
        for start in stride(from: 0, to: input.count, by: 117) {
            let part = input.subdata(in: start..<min(start + 117, input.count))
            var error: Unmanaged<CFError>?
            guard let encrypted = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionPKCS1,
                                                             part as CFData, &error) else {
                throw error?.takeRetainedValue() ?? CloudError.invalidResponse as Error
            }
            result.append(encrypted as Data)
        }
        return result.base64EncodedString()
    }

    static func decode(_ encoded: String, key: Data, publicKey: SecKey) throws -> Data {
        guard key.count == 16, SecKeyGetBlockSize(publicKey) == 128,
              let input = Data(base64Encoded: encoded), !input.isEmpty, input.count % 128 == 0 else {
            throw CloudError.invalidResponse
        }
        var decoded = Data()
        for start in stride(from: 0, to: input.count, by: 128) {
            let block = input.subdata(in: start..<(start + 128))
            var error: Unmanaged<CFError>?
            guard let value = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionRaw, block as CFData, &error) else {
                throw error?.takeRetainedValue() ?? CloudError.invalidResponse as Error
            }
            let raw = Array(value as Data)
            guard raw.count == 128, raw[0] == 0, raw[1] == 1 || raw[1] == 2,
                  let separator = raw[2...].firstIndex(of: 0), separator >= 10, separator < 127 else {
                throw CloudError.invalidResponse
            }
            decoded.append(contentsOf: raw[(separator + 1)...])
        }
        guard decoded.count > 16 else { throw CloudError.invalidResponse }
        let salt = Array(decoded.prefix(16))
        var body = Array(decoded.dropFirst(16))
        xor(&body, key: derived(salt, length: 12))
        body.reverse()
        xor(&body, key: derived(Array(key), length: 4))
        return Data(body)
    }
}
