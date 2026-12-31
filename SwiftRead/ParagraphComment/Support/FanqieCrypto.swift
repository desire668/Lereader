import CommonCrypto
import Foundation

enum FanqieSM3 {
    static func hash(_ data: Data) -> Data {
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 {
            message.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift)))
        }

        var state: [UInt32] = [
            0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600,
            0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e
        ]

        for blockStart in stride(from: 0, to: message.count, by: 64) {
            var words = [UInt32](repeating: 0, count: 68)
            for index in 0..<16 {
                let offset = blockStart + index * 4
                words[index] = (UInt32(message[offset]) << 24)
                    | (UInt32(message[offset + 1]) << 16)
                    | (UInt32(message[offset + 2]) << 8)
                    | UInt32(message[offset + 3])
            }
            for index in 16..<68 {
                let mixed = words[index - 16] ^ words[index - 9] ^ rotateLeft(words[index - 3], 15)
                words[index] = p1(mixed) ^ rotateLeft(words[index - 13], 7) ^ words[index - 6]
            }
            var expanded = [UInt32](repeating: 0, count: 64)
            for index in 0..<64 {
                expanded[index] = words[index] ^ words[index + 4]
            }

            var a = state[0]
            var b = state[1]
            var c = state[2]
            var d = state[3]
            var e = state[4]
            var f = state[5]
            var g = state[6]
            var h = state[7]
            for index in 0..<64 {
                let constant: UInt32 = index < 16 ? 0x79cc4519 : 0x7a879d8a
                let ss1 = rotateLeft(
                    rotateLeft(a, 12) &+ e &+ rotateLeft(constant, index),
                    7)
                let ss2 = ss1 ^ rotateLeft(a, 12)
                let ff = index < 16 ? (a ^ b ^ c) : ((a & b) | (a & c) | (b & c))
                let gg = index < 16 ? (e ^ f ^ g) : ((e & f) | ((~e) & g))
                let tt1 = ff &+ d &+ ss2 &+ expanded[index]
                let tt2 = gg &+ h &+ ss1 &+ words[index]
                d = c
                c = rotateLeft(b, 9)
                b = a
                a = tt1
                h = g
                g = rotateLeft(f, 19)
                f = e
                e = p0(tt2)
            }
            state[0] ^= a
            state[1] ^= b
            state[2] ^= c
            state[3] ^= d
            state[4] ^= e
            state[5] ^= f
            state[6] ^= g
            state[7] ^= h
        }

        var result = Data()
        for word in state {
            result.append(UInt8(truncatingIfNeeded: word >> 24))
            result.append(UInt8(truncatingIfNeeded: word >> 16))
            result.append(UInt8(truncatingIfNeeded: word >> 8))
            result.append(UInt8(truncatingIfNeeded: word))
        }
        return result
    }

    private static func rotateLeft(_ value: UInt32, _ count: Int) -> UInt32 {
        let shift = count & 31
        guard shift != 0 else { return value }
        return (value << shift) | (value >> (32 - shift))
    }

    private static func p0(_ value: UInt32) -> UInt32 {
        value ^ rotateLeft(value, 9) ^ rotateLeft(value, 17)
    }

    private static func p1(_ value: UInt32) -> UInt32 {
        value ^ rotateLeft(value, 15) ^ rotateLeft(value, 23)
    }
}

enum FanqieCrypto {
    static let signKey = Data([
        0xac, 0x1a, 0xda, 0xae, 0x95, 0xa7, 0xaf, 0x94,
        0xa5, 0x11, 0x4a, 0xb3, 0xb3, 0xa9, 0x7d, 0xd8,
        0x00, 0x50, 0xaa, 0x0a, 0x39, 0x31, 0x4c, 0x40,
        0x52, 0x8c, 0xae, 0xc9, 0x52, 0x56, 0xc2, 0x8c
    ])
    static let innerSalt = Data([0xf2, 0x81, 0x61, 0x6f])
    static let hardcodedContentKey = Data([
        0xac, 0x25, 0xc6, 0x7d, 0xdd, 0x8f, 0x38, 0xc1,
        0xb3, 0x7a, 0x23, 0x48, 0x82, 0x8e, 0x22, 0x2e
    ])
    static let aid: UInt64 = 1967
    static let ladonAid: UInt64 = 3019
    static let licenseID: UInt64 = 1_611_921_764
    static let sdkVersionString = "v04.04.05-ov-android"
    static let sdkVersion: UInt64 = 134_744_640
    static let simonZ: UInt64 = 0x3DC94C3A046D678B

    static func md5(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }

    static func aesCBC(data: Data,
                       key: Data,
                       iv: Data,
                       encrypt: Bool) -> Data? {
        guard key.count == kCCKeySizeAES128
                || key.count == kCCKeySizeAES192
                || key.count == kCCKeySizeAES256,
              iv.count == kCCBlockSizeAES128 else { return nil }
        let capacity = data.count + kCCBlockSizeAES128
        var output = Data(count: capacity)
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outputBuffer in
            data.withUnsafeBytes { inputBuffer in
                key.withUnsafeBytes { keyBuffer in
                    iv.withUnsafeBytes { ivBuffer in
                        CCCrypt(encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuffer.baseAddress,
                                key.count,
                                ivBuffer.baseAddress,
                                inputBuffer.baseAddress,
                                data.count,
                                outputBuffer.baseAddress,
                                capacity,
                                &outputLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(output.prefix(outputLength))
    }

    static func encryptLadon(khronos: Int64, random4: Data = randomBytes(4)) -> String {
        let data = Data("\(khronos)-\(licenseID)-\(ladonAid)".utf8)
        let keygen = random4 + Data(String(aid).utf8)
        let md5Hex = md5(keygen).map { String(format: "%02x", $0) }.joined()
        let table = buildLadonHashTable(md5Hex)
        let padded = pkcs7Pad(data, blockSize: 16)
        var encrypted = Data()
        for offset in stride(from: 0, to: padded.count, by: 16) {
            let block = padded.subdata(in: offset..<(offset + 16))
            encrypted.append(encryptLadonBlock(table: table, block: block))
        }
        return (random4 + encrypted).base64EncodedString()
    }

    static func encryptArgus(query: String,
                             timestamp: Int64,
                             deviceID: String,
                             versionName: String = "7.3.7.33",
                             deviceType: String = "P30",
                             osVersion: String = "12",
                             randValue: UInt64? = nil) -> String {
        let randomValue = randValue ?? (UInt64.random(in: 0...UInt64(0x7FFFFFFF)))
        var payload = Data()
        payload.append(pbVarint(1, u32ShiftLeft(0x20200929, 1)))
        payload.append(pbVarint(2, 2))
        payload.append(pbVarint(3, randomValue))
        payload.append(pbString(4, String(aid)))
        payload.append(pbString(5, deviceID))
        payload.append(pbString(6, String(licenseID)))
        payload.append(pbString(7, versionName))
        payload.append(pbString(8, sdkVersionString))
        payload.append(pbVarint(9, sdkVersion))
        payload.append(pbBytes(10, Data(repeating: 0, count: 8)))
        payload.append(pbVarint(11, 0))
        payload.append(pbVarint(12, u32ShiftLeft(UInt64(timestamp), 1)))
        payload.append(pbBytes(13, bodyHash(nil)))
        payload.append(pbBytes(14, queryHash(query)))
        payload.append(pbVarint(20, 738))

        var device = Data()
        device.append(pbString(1, deviceType))
        device.append(pbString(2, osVersion))
        device.append(pbString(3, "googleplay"))
        device.append(pbVarint(4, 0x48000000))
        payload.append(pbBytes(23, device))

        let padded = pkcs7Pad(payload, blockSize: 16)
        let encryptedPayload = simonEncrypt(padded, key: deriveInnerKey())
        let prefix = Data([0xF2, 0xF7, 0xFC, 0xFF, 0xF2, 0xF7, 0xFC, 0xFF])
        let inner = encryptEncPB(prefix + encryptedPayload,
                                 length: encryptedPayload.count + 8)
        let head = Data([0xA6, 0x6E, 0xAD, 0x9F, 0x77, 0x01, 0xD0, 0x0C, 0x18])
        let buffer = head + inner + Data("ao".utf8)
        let aesKey = md5(Data(signKey.prefix(16)))
        let aesIV = md5(Data(signKey.suffix(16)))
        guard let encrypted = aesCBC(data: buffer, key: aesKey, iv: aesIV, encrypt: true) else {
            return ""
        }
        return (Data([0xF2, 0x81]) + encrypted).base64EncodedString()
    }

    static func encodeQuery(_ items: [(String, String)]) -> String {
        items.map { key, value in
            var encodedValue = urlEncode(value)
            if key == "item_ids" {
                encodedValue = encodedValue.replacingOccurrences(of: "%2C", with: ",")
            }
            return "\(urlEncode(key))=\(encodedValue)"
        }.joined(separator: "&")
    }

    static func urlEncode(_ value: String) -> String {
        var result = ""
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        for byte in value.utf8 {
            if byte < 128, let scalar = UnicodeScalar(Int(byte)), allowed.contains(scalar) {
                result.append(Character(scalar))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result.replacingOccurrences(of: "%2A", with: "*")
            .replacingOccurrences(of: "%2B", with: "+")
    }

    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    static func randomHex(_ byteCount: Int) -> String {
        randomBytes(byteCount).map { String(format: "%02x", $0) }.joined()
    }

    static func pkcs7Pad(_ data: Data, blockSize: Int) -> Data {
        let remainder = data.count % blockSize
        let padding = blockSize - remainder
        return data + Data(repeating: UInt8(padding), count: padding)
    }

    private static func deriveInnerKey() -> Data {
        FanqieSM3.hash(signKey + innerSalt + signKey)
    }

    private static func bodyHash(_ stubHex: String?) -> Data {
        let raw: Data
        if let stubHex, let decoded = Data(hexString: stubHex), !decoded.isEmpty {
            raw = decoded
        } else {
            raw = Data(repeating: 0, count: 16)
        }
        return Data(FanqieSM3.hash(raw).prefix(6))
    }

    private static func queryHash(_ query: String) -> Data {
        let raw = query.isEmpty ? Data(repeating: 0, count: 16) : Data(query.utf8)
        return Data(FanqieSM3.hash(raw).prefix(6))
    }

    private static func buildLadonHashTable(_ md5Hex: String) -> Data {
        var bytes = [UInt8](repeating: 0, count: 288)
        let ascii = Array(md5Hex.prefix(32).utf8)
        for index in ascii.indices { bytes[index] = ascii[index] }
        var first = leToUInt64(bytes, offset: 0)
        var second = leToUInt64(bytes, offset: 8)
        var queue = [leToUInt64(bytes, offset: 16), leToUInt64(bytes, offset: 24)]
        for index in 0..<0x22 {
            let previous = first
            var value = rotateRight(second, 8)
            value = value &+ previous
            value ^= UInt64(index)
            queue.append(value)
            value ^= rotateRight(previous, 61)
            let encoded = uint64Bytes(value)
            for byteIndex in 0..<8 {
                bytes[(index + 1) * 8 + byteIndex] = encoded[byteIndex]
            }
            first = value
            second = queue.removeFirst()
        }
        return Data(bytes)
    }

    private static func encryptLadonBlock(table: Data, block: Data) -> Data {
        let tableBytes = [UInt8](table)
        let blockBytes = [UInt8](block)
        var data0 = leToUInt64(blockBytes, offset: 0)
        var data1 = leToUInt64(blockBytes, offset: 8)
        for index in 0..<0x22 {
            let hash = leToUInt64(tableBytes, offset: index * 8)
            data1 = hash ^ (data0 &+ rotateRight(data1, 8))
            data0 = data1 ^ rotateRight(data0, 0x3D)
        }
        return uint64Bytes(data0) + uint64Bytes(data1)
    }

    private static func simonKeyExpansion(_ key: Data) -> [UInt64] {
        let bytes = [UInt8](key)
        var roundKeys = [UInt64](repeating: 0, count: 73)
        for index in 1...4 {
            roundKeys[index] = leToUInt64(bytes, offset: (index - 1) * 8)
        }
        for index in 5...72 {
            var temp = rotateRight(roundKeys[index - 1], 3) ^ roundKeys[index - 3]
            temp ^= rotateRight(temp, 1)
            let shift = (index - 5) % 62
            let bit = (simonZ >> UInt64(shift)) & 1
            let inverted = ~roundKeys[index - 4]
            roundKeys[index] = inverted ^ temp ^ bit ^ 3
        }
        return roundKeys
    }

    private static func simonEncryptBlock(_ block: Data, roundKeys: [UInt64]) -> Data {
        let bytes = [UInt8](block)
        var left = leToUInt64(bytes, offset: 0)
        var right = leToUInt64(bytes, offset: 8)
        for index in 1...72 {
            let previous = right
            let mixed = rotateLeft(right, 1) & rotateLeft(right, 8)
            right = left ^ mixed ^ rotateLeft(right, 2) ^ roundKeys[index]
            left = previous
        }
        return uint64Bytes(left) + uint64Bytes(right)
    }

    private static func simonEncrypt(_ data: Data, key: Data) -> Data {
        guard data.count % 16 == 0, key.count == 32 else { return Data() }
        let roundKeys = simonKeyExpansion(key)
        let bytes = [UInt8](data)
        var result = Data()
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            result.append(simonEncryptBlock(Data(bytes[offset..<(offset + 16)]),
                                            roundKeys: roundKeys))
        }
        return result
    }

    private static func encryptEncPB(_ data: Data, length: Int) -> Data {
        var bytes = [UInt8](data)
        guard length <= bytes.count, length >= 8 else { return Data() }
        let prefix = Array(bytes[0..<8])
        for index in 8..<length {
            bytes[index] ^= prefix[index % 8]
        }
        return Data(bytes.reversed())
    }

    private static func varint(_ value: UInt64) -> Data {
        var number = UInt32(truncatingIfNeeded: value)
        var bytes: [UInt8] = []
        while number >= 0x80 {
            bytes.append(UInt8((number & 0x7F) | 0x80))
            number >>= 7
        }
        bytes.append(UInt8(number))
        return Data(bytes)
    }

    private static func pbField(_ index: UInt64, wire: UInt64, payload: Data) -> Data {
        var result = varint((index << 3) | wire)
        result.append(payload)
        return result
    }

    private static func pbVarint(_ index: UInt64, _ value: UInt64) -> Data {
        pbField(index, wire: 0, payload: varint(value))
    }

    private static func pbBytes(_ index: UInt64, _ data: Data) -> Data {
        var payload = varint(UInt64(data.count))
        payload.append(data)
        return pbField(index, wire: 2, payload: payload)
    }

    private static func pbString(_ index: UInt64, _ value: String) -> Data {
        pbBytes(index, Data(value.utf8))
    }

    private static func u32ShiftLeft(_ value: UInt64, _ shift: Int) -> UInt64 {
        UInt64(UInt32(truncatingIfNeeded: value) << shift)
    }

    private static func leToUInt64(_ bytes: [UInt8], offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return value
    }

    private static func uint64Bytes(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64($0 * 8)) })
    }

    private static func rotateRight(_ value: UInt64, _ count: Int) -> UInt64 {
        let shift = count & 63
        guard shift != 0 else { return value }
        return (value >> UInt64(shift)) | (value << UInt64(64 - shift))
    }

    private static func rotateLeft(_ value: UInt64, _ count: Int) -> UInt64 {
        let shift = count & 63
        guard shift != 0 else { return value }
        return (value << UInt64(shift)) | (value >> UInt64(64 - shift))
    }
}

private extension Data {
    init?(hexString: String) {
        let characters = Array(hexString)
        guard characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2)
        var index = 0
        while index < characters.count {
            let pair = String(characters[index...index + 1])
            guard let value = UInt8(pair, radix: 16) else { return nil }
            bytes.append(value)
            index += 2
        }
        self.init(bytes)
    }
}
