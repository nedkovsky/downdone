import CryptoKit
import Foundation

// Arguments contain only the public key and public signature, never private material.
let archive = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]), options: .mappedIfSafe)
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: CommandLine.arguments[2])!)
let signature = Data(base64Encoded: CommandLine.arguments[3])!
guard key.isValidSignature(signature, for: archive) else {
    fputs("Sparkle archive EdDSA signature verification failed\n", stderr)
    exit(1)
}
