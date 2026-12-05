import AppKit
import QuickLookUI

@MainActor
public final class QuickLookController: NSObject, QLPreviewPanelDataSource {
    public static let shared = QuickLookController()
    private var previewURLs: [URL] = []

    private override init() {
        super.init()
    }

    public func preview(url: URL) {
        previewURLs = [url]
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.reloadData()
        if panel.isVisible {
            panel.orderFront(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    public nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURLs.count }
    }

    public nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            previewURLs[index] as NSURL
        }
    }
}
