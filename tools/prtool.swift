// prtool — release helper for Photo Repair updates (Ed25519 via CryptoKit).
//   prtool genkey                 → prints "<private-b64> <public-b64>" (release.sh stores the private key in the Keychain)
//   prtool sign <file>            → reads the private key (base64) on stdin, prints the signature (base64)
//   prtool verify <file> <sig> <public-b64>
import Foundation
import CryptoKit

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
let a = CommandLine.arguments
guard a.count >= 2 else { fail("usage: prtool genkey | sign <file> | verify <file> <sig> <pub>") }
switch a[1] {
case "genkey":
    let k = Curve25519.Signing.PrivateKey()
    print(k.rawRepresentation.base64EncodedString(), k.publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard a.count == 3, let file = FileManager.default.contents(atPath: a[2]) else { fail("can't read file") }
    let keyB64 = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let raw = Data(base64Encoded: keyB64), let k = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { fail("bad private key") }
    guard let sig = try? k.signature(for: file) else { fail("signing failed") }
    print(sig.base64EncodedString())
case "verify":
    guard a.count == 5, let file = FileManager.default.contents(atPath: a[2]), let sig = Data(base64Encoded: a[3]),
          let pubRaw = Data(base64Encoded: a[4]), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubRaw) else { fail("bad input") }
    if pub.isValidSignature(sig, for: file) { print("valid") } else { fail("INVALID signature") }
default: fail("unknown command")
}
