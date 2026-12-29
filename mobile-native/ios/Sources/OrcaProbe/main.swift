import Foundation
import OrcaProtocol
import OrcaTransport

@main
struct Probe {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 2, args[0] == "--hello-only",
           let url = PairingOffer.directURL(args[1]), ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host ?? "") {
            print(try await HostDialer.probeHello(url: url))
        } else if args == ["--status-stdin"], let line = readLine() {
            let offer = try PairingOffer.parse(line)
            guard let url = offer.directURL, let key = Data(base64Encoded: offer.publicKeyB64) else {
                throw OrcaError.malformed("The probe requires a direct pairing offer.")
            }
            let host = try await HostDialer.direct(url: url, publicKey: key, credential: .token(offer.deviceToken))
            do {
                let result = try await host.channel.call("status.get", .object(["probe": .bool(true)]))
                guard result["runtimeId"].string != nil else { throw OrcaError.malformed("No runtime identity in status.") }
                let status = try await host.channel.call("status.get", .object([:]))
                guard status["runtimeId"] == result["runtimeId"],
                      let capabilities = status["capabilities"].array else {
                    throw OrcaError.malformed("Full status did not identify the same runtime and its capabilities.")
                }
                print("Authenticated Orca v2; status.get returned the runtime identity and \(capabilities.count) capabilities.")
                await host.channel.disconnect()
            } catch {
                await host.channel.disconnect()
                throw error
            }
        } else {
            print("orca-native-probe --hello-only ws://127.0.0.1:6768")
            print("orca-native-probe --status-stdin < disposable-pairing-offer")
        }
    }
}
