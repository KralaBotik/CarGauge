import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Streaming SHA-256. Device builds use CryptoKit. The portable implementation
/// lets the Linux package validate exactly the same backup container format.
struct BackupDigest {
    #if canImport(CryptoKit)
    private var state = SHA256()

    mutating func update(_ data: Data) { state.update(data: data) }
    mutating func finish() -> Data { Data(state.finalize()) }
    #else
    private var words: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    ]
    private var count = UInt64(0)
    private var remainder: [UInt8] = []
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    mutating func update(_ data: Data) {
        count += UInt64(data.count)
        let bytes = remainder + data
        let full = bytes.count / 64 * 64
        var schedule = [UInt32](repeating: 0, count: 64)
        for index in stride(from: 0, to: full, by: 64) {
            compress(bytes, index: index, schedule: &schedule)
        }
        remainder = Array(bytes[full...])
    }

    mutating func finish() -> Data {
        let bits = count * 8
        var padding: [UInt8] = [0x80]
        padding += [UInt8](repeating: 0, count: (119 - remainder.count) % 64)
        for shift in stride(from: 56, through: 0, by: -8) {
            padding.append(UInt8(truncatingIfNeeded: bits >> shift))
        }
        update(Data(padding))
        return Data(words.flatMap { word in
            stride(from: 24, through: 0, by: -8).map { UInt8(truncatingIfNeeded: word >> $0) }
        })
    }

    private static func rotate(_ value: UInt32, _ bit: UInt32) -> UInt32 {
        (value >> bit) | (value << (32 - bit))
    }

    private mutating func compress(_ bytes: [UInt8], index: Int, schedule: inout [UInt32]) {
        for entry in 0..<16 {
            let i = index + entry * 4
            schedule[entry] = UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16
                | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3])
        }
        for i in 16..<64 {
            let x = schedule[i - 15]
            let y = schedule[i - 2]
            let s0 = Self.rotate(x, 7) ^ Self.rotate(x, 18) ^ (x >> 3)
            let s1 = Self.rotate(y, 17) ^ Self.rotate(y, 19) ^ (y >> 10)
            schedule[i] = schedule[i - 16] &+ s0 &+ schedule[i - 7] &+ s1
        }
        var a = words[0], b = words[1], c = words[2], d = words[3]
        var e = words[4], f = words[5], g = words[6], h = words[7]
        for i in 0..<64 {
            let s1 = Self.rotate(e, 6) ^ Self.rotate(e, 11) ^ Self.rotate(e, 25)
            let choice = (e & f) ^ (~e & g)
            let t1 = h &+ s1 &+ choice &+ Self.k[i] &+ schedule[i]
            let s0 = Self.rotate(a, 2) ^ Self.rotate(a, 13) ^ Self.rotate(a, 22)
            let majority = (a & b) ^ (a & c) ^ (b & c)
            let t2 = s0 &+ majority
            h = g; g = f; f = e; e = d &+ t1
            d = c; c = b; b = a; a = t1 &+ t2
        }
        words[0] &+= a; words[1] &+= b; words[2] &+= c; words[3] &+= d
        words[4] &+= e; words[5] &+= f; words[6] &+= g; words[7] &+= h
    }
    #endif

    static func bytes(_ input: Data) -> Data {
        var digest = Self()
        digest.update(input)
        return digest.finish()
    }
}
