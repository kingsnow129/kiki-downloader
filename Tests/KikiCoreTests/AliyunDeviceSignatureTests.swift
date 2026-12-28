import Foundation
import secp256k1
import Testing
@testable import KikiDownloader

@Suite
struct AliyunDeviceSignatureTests {
    @Test
    func signatureRecoversRegisteredPublicKey() throws {
        let privateKey = Data(repeating: 0, count: 31) + Data([1])
        let device = "test-device"
        let user = "test-user"
        let signed = try AliyunDeviceSignature.sign(privateKey: privateKey, deviceID: device, userID: user)
        let signature = try #require(hexData(signed.signature))
        #expect(signature.count == 65)
        let recovery = try secp256k1.Recovery.ECDSASignature(
            compactRepresentation: signature.prefix(64), recoveryId: Int32(signature[64])
        )
        let message = Data("5dde4e1bdf9e4966b387ba58f4b3fdc3:\(device):\(user):0".utf8)
        let publicKey = try secp256k1.Recovery.PublicKey(message, signature: recovery, format: .uncompressed)
        #expect(publicKey.dataRepresentation == hexData(signed.publicKey))
    }

    @Test
    func rejectsInvalidKeyOrIdentity() throws {
        #expect(throws: (any Error).self) {
            try AliyunDeviceSignature.sign(privateKey: Data(), deviceID: "device", userID: "user")
        }
        #expect(throws: (any Error).self) {
            try AliyunDeviceSignature.sign(privateKey: Data(repeating: 1, count: 32), deviceID: "", userID: "user")
        }
    }

    private func hexData(_ value: String) -> Data? {
        guard value.count.isMultiple(of: 2) else { return nil }
        var result = Data()
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            result.append(byte)
            index = next
        }
        return result
    }
}
