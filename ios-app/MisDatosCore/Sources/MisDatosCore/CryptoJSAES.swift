import CommonCrypto
import CryptoKit
import Foundation

/// Equivalente a `CryptoJS.AES.encrypt(texto, "frase")` / `decrypt`: formato OpenSSL "Salted__",
/// llave e IV con EVP_BytesToKey (MD5, 1 iteración) y AES-256-CBC con relleno PKCS#7.
public enum CryptoJSAES {
    /// Base64 de "Salted__" + sal (8 bytes) + cifrado.
    public static func encrypt(_ plaintext: String, passphrase: String, salt: Data? = nil) throws -> String {
        let salt = salt ?? Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        let (key, iv) = evpBytesToKey(Data(passphrase.utf8), salt: salt)
        let cipher = try aesCBC(CCOperation(kCCEncrypt), Data(plaintext.utf8), key: key, iv: iv)
        return (Data("Salted__".utf8) + salt + cipher).base64EncodedString()
    }

    public static func decrypt(_ base64: String, passphrase: String) throws -> String {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)), raw.count > 16,
              raw.prefix(8) == Data("Salted__".utf8) else { throw CarrierError.carrier("Cifrado de AT&T inválido") }
        let salt = raw.subdata(in: 8..<16)
        let (key, iv) = evpBytesToKey(Data(passphrase.utf8), salt: salt)
        let plain = try aesCBC(CCOperation(kCCDecrypt), raw.subdata(in: 16..<raw.count), key: key, iv: iv)
        guard let text = String(data: plain, encoding: .utf8) else { throw CarrierError.carrier("Descifrado de AT&T inválido") }
        return text
    }

    /// D_i = MD5(D_{i-1} || frase || sal) hasta juntar 32 bytes de llave + 16 de IV.
    static func evpBytesToKey(_ pass: Data, salt: Data) -> (key: Data, iv: Data) {
        var derived = Data()
        var block = Data()
        while derived.count < 48 {
            block = Data(Insecure.MD5.hash(data: block + pass + salt))
            derived += block
        }
        return (derived.prefix(32), derived.subdata(in: 32..<48))
    }

    private static func aesCBC(_ op: CCOperation, _ input: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            input.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, input.count, outPtr.baseAddress, outCapacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw CarrierError.carrier("AES falló (\(status))") }
        return out.prefix(moved)
    }
}
