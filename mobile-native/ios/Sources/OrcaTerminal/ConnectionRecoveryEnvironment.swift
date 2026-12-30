import SwiftUI

public struct UIConnectionRecovery: Equatable, Sendable {
    public let active: Bool
    public let revision: Int

    public init(active: Bool = true, revision: Int = 0) {
        self.active = active
        self.revision = revision
    }
}

extension EnvironmentValues {
    @Entry public var orcaRecovery = UIConnectionRecovery()
}
