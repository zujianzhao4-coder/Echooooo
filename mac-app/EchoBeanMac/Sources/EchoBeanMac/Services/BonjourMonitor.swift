import Foundation
import Network

@MainActor
final class BonjourMonitor: ObservableObject {
    @Published var isBroadcasting: Bool = false
    @Published var discoveredServiceName: String?

    private var browser: NWBrowser?

    func start() {
        stop()
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_echobean._tcp", domain: "local.")
        let params = NWParameters()
        params.includePeerToPeer = true

        let browser = NWBrowser(for: descriptor, using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let names: [String] = results.compactMap { result in
                if case .service(let name, _, _, _) = result.endpoint {
                    return name
                }
                return nil
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isBroadcasting = !names.isEmpty
                self.discoveredServiceName = names.first
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor [weak self] in
                    self?.isBroadcasting = false
                }
            }
        }
        browser.start(queue: DispatchQueue(label: "com.echobean.mac.bonjour"))
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isBroadcasting = false
        discoveredServiceName = nil
    }
}
