import CryptoKit
import Foundation

public nonisolated enum OTAReleaseTrust {
    public enum TrustError: Error { case productionKeyUnavailable }

    // Set only to the public key from the independently provisioned production signer.
    // An unconfigured build fails closed and cannot authenticate a production update.
    private static let productionKeyBase64 = "iHmlz2QUUgCzVYoBFkXAvH+TiUYce/DAE2BMA4LGd+Q="

    public static func productionKey() throws -> Curve25519.Signing.PublicKey {
        guard let data = Data(base64Encoded: productionKeyBase64), data.count == 32 else {
            throw TrustError.productionKeyUnavailable
        }
        return try Curve25519.Signing.PublicKey(rawRepresentation: data)
    }
}
