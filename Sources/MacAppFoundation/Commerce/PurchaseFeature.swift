import Foundation

/// One app capability presented consistently across purchase surfaces.
public struct PurchaseFeature: Identifiable, Hashable, Sendable {
    public let id: String
    public var systemImage: String
    public var title: String
    public var paywallTitle: String?
    public var message: String
    public var freeValue: String
    public var proValue: String

    var resolvedPaywallTitle: String {
        if let paywallTitle {
            let trimmed = paywallTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return title
    }

    public init(
        id: String,
        systemImage: String,
        title: String,
        paywallTitle: String? = nil,
        message: String,
        freeValue: String,
        proValue: String
    ) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.systemImage = systemImage
        self.title = title
        self.paywallTitle = paywallTitle
        self.message = message
        self.freeValue = freeValue
        self.proValue = proValue
    }
}
