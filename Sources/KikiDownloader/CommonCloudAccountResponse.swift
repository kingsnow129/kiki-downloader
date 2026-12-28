import Foundation

struct CommonCloudAccountResponse: Decodable {
    struct DataValue: Decodable {
        let nickname: String?
        let id: Identifier?
        let accountID: Identifier?
        let uid: Identifier?
        let userID: Identifier?

        enum CodingKeys: String, CodingKey {
            case nickname, id, uid
            case accountID = "account_id"
            case userID = "user_id"
        }
    }

    struct Identifier: Decodable {
        let value: String
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                value = string
            } else {
                value = String(try container.decode(Int64.self))
            }
        }
    }

    let success: Bool
    let data: DataValue?
}
