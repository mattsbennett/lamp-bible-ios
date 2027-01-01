import QuickLook
import SwiftUI

/// Messages does nothing on a tap of a file that has no preview. This one
/// names the module, and says how to open it from there. It has no button for
/// that: iOS refuses to let a preview open its app, and Messages offers Copy to
/// Lamp Bible only on iOS's own page.
final class PreviewViewController: UIViewController, QLPreviewingController {
    func preparePreviewOfFile(at url: URL) async throws {
        let summary = await Task.detached { LampFileSummary(reading: url) }.value
        let host = UIHostingController(rootView: LampFilePreviewView(summary: summary))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

struct LampFilePreviewView: View {
    let summary: LampFileSummary

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "book.closed.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(summary.title).font(.title2.bold())
                Text(summary.kind).foregroundStyle(.secondary)
                Text("To open it, tap Share, then choose Lamp Bible.")
                    .padding(.top, 12)
            }
            .multilineTextAlignment(.center)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }
}
