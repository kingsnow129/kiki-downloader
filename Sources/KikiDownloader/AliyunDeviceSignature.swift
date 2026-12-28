import Foundation
import secp256k1

struct AliyunDeviceSignature {
    let publicKey: String
    let signature: String

    static func generatePrivateKey() throws -> Data {
        try secp256k1.Recovery.PrivateKey(format: .uncompressed).dataRepresentation
    }

    static func sign(privateKey: Data, deviceID: String, userID: String) throws -> AliyunDeviceSignature {
        guard !deviceID.isEmpty, !userID.isEmpty else { throw CloudError.invalidResponse }
        let key = try secp256k1.Recovery.PrivateKey(dataRepresentation: privateKey, format: .uncompressed)
        let message = Data("5dde4e1bdf9e4966b387ba58f4b3fdc3:\(deviceID):\(userID):0".utf8)
        let compact = try key.signature(for: message).compactRepresentation
        guard (0...3).contains(compact.recoveryId) else { throw CloudError.invalidResponse }
        return AliyunDeviceSignature(publicKey: key.publicKey.dataRepresentation.hexString,
                                     signature: (compact.signature + Data([UInt8(compact.recoveryId)])).hexString)
    }
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
