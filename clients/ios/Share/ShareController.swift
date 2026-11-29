import UIKit
import UniformTypeIdentifiers

final class ShareController: UIViewController {
    private var started = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        view.backgroundColor = .systemBackground
        let indicator = UIActivityIndicatorView(style: .large)
        indicator.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        indicator.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        view.addSubview(indicator)
        indicator.startAnimating()
        Task {
            do {
                let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
                let providers = items.flatMap { $0.attachments ?? [] }
                guard !providers.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                for provider in providers { try await SharedInbox.stage(provider) }
                extensionContext?.completeRequest(returningItems: nil)
            } catch {
                extensionContext?.cancelRequest(withError: error)
            }
        }
    }

}
