import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import EchoBeanCore

enum PairingQRRouteMode: String, CaseIterable, Identifiable {
    case lan = "lan"
    case remote = "remote"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lan: return "局域网直连"
        case .remote: return "异地组网 / Tailscale"
        }
    }
}

struct PairingQRPayloadInfo: Equatable {
    let pairingURL: String
    let displayEndpoint: String
    let isHTTPS: Bool
    let isDetectedTailscale: Bool
    let isCustomRemote: Bool
}

enum PairingQRHelper {
    static func resolve(
        mode: PairingQRRouteMode,
        health: HealthResponse?,
        fallbackPort: Int,
        token: String,
        customRemoteHost: String
    ) -> PairingQRPayloadInfo {
        let port = health?.port ?? fallbackPort
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)

        switch mode {
        case .lan:
            let displayEndpoint = health.map { "http://\($0.lanIP):\($0.port)" } ?? "http://127.0.0.1:\(port)"
            return PairingQRPayloadInfo(
                pairingURL: health?.pairingURL ?? "",
                displayEndpoint: displayEndpoint,
                isHTTPS: false,
                isDetectedTailscale: false,
                isCustomRemote: false
            )
        case .remote:
            let trimmedCustom = customRemoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCustom.isEmpty,
               let resolved = EndpointURLResolver.resolve(host: trimmedCustom, port: port, explicitPort: false) {
                var comps = URLComponents()
                comps.scheme = "echobean"
                comps.host = "pair"
                var items = [URLQueryItem(name: "host", value: resolved.baseURLString)]
                if let resolvedPort = resolved.port {
                    items.append(URLQueryItem(name: "port", value: String(resolvedPort)))
                }
                if !cleanToken.isEmpty {
                    items.append(URLQueryItem(name: "token", value: cleanToken))
                }
                comps.queryItems = items
                return PairingQRPayloadInfo(
                    pairingURL: comps.string ?? "",
                    displayEndpoint: resolved.baseURLString,
                    isHTTPS: resolved.scheme == "https",
                    isDetectedTailscale: false,
                    isCustomRemote: true
                )
            }

            if let tsPair = health?.tailscalePairingURL, !tsPair.isEmpty {
                let displayEndpoint: String
                let isHTTPS: Bool
                if let httpsURL = health?.tailscaleHTTPSURL, !httpsURL.isEmpty {
                    displayEndpoint = httpsURL
                    isHTTPS = true
                } else if let tsIP = health?.tailscaleIP, !tsIP.isEmpty {
                    displayEndpoint = "http://\(tsIP):\(port)"
                    isHTTPS = false
                } else if let tsDNS = health?.tailscaleDNSName, !tsDNS.isEmpty {
                    displayEndpoint = "http://\(tsDNS):\(port)"
                    isHTTPS = false
                } else {
                    displayEndpoint = tsPair
                    isHTTPS = tsPair.contains("https://") || tsPair.contains("https%3A%2F%2F")
                }
                return PairingQRPayloadInfo(
                    pairingURL: tsPair,
                    displayEndpoint: displayEndpoint,
                    isHTTPS: isHTTPS,
                    isDetectedTailscale: true,
                    isCustomRemote: false
                )
            }

            return PairingQRPayloadInfo(
                pairingURL: "",
                displayEndpoint: "",
                isHTTPS: false,
                isDetectedTailscale: false,
                isCustomRemote: false
            )
        }
    }
}

enum QRCodeRenderer {
    static func render(string: String, size: CGFloat = 220) -> NSImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return nil
        }

        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else {
            return nil
        }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else {
            return nil
        }

        let scale = max(1.0, floor(size / max(extent.width, extent.height)))
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }

        let nsImage = NSImage(size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
        nsImage.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .none
        NSImage(cgImage: cgImage, size: nsImage.size).draw(
            in: NSRect(origin: .zero, size: nsImage.size)
        )
        nsImage.unlockFocus()
        return nsImage
    }
}
