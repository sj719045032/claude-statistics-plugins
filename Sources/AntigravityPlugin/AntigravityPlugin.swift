import ClaudeStatisticsKit
import Foundation
import SwiftUI

/// Google Antigravity provider plugin (Desktop 2.0, IDE, and `agy` CLI).
///
/// Scans local Antigravity conversation summaries (`conversation_summaries.db`)
/// and streaming JSONL transcripts (`brain/<id>/.system_generated/logs/transcript.jsonl`)
/// across Desktop (`~/.gemini/antigravity`), CLI (`~/.gemini/antigravity-cli`),
/// and IDE (`~/.gemini/antigravity-ide`), and integrates lifecycle hooks via
/// `~/.gemini/config/hooks.json`.
@MainActor
@objc(AntigravityPlugin)
public final class AntigravityPlugin: NSObject, ProviderPlugin, ProviderHookNormalizing {
    public static let manifest = PluginManifest(bundle: Bundle(for: AntigravityPlugin.self))!

    public override init() {
        super.init()
        PluginToolAliasStore.register(providerId: "antigravity", table: AntigravityToolNames.table)
        PluginDescriptorStore.register(self.descriptor)
    }

    public var descriptor: ProviderDescriptor {
        ProviderDescriptor(
            id: "antigravity",
            displayName: "Antigravity",
            iconAssetName: "AntigravityProviderIcon",
            accentColor: Color(red: 0.34, green: 0.44, blue: 0.98),
            badgeColor: Color(red: 0.34, green: 0.44, blue: 0.98),
            notchEnabledDefaultsKey: "notch.enabled.antigravity",
            capabilities: ProviderCapabilities(
                supportsCost: true,
                supportsUsage: true,
                supportsProfile: false,
                supportsStatusLine: false,
                supportsExactPricing: false,
                supportsResume: true,
                supportsNewSession: true
            ),
            resolveToolAlias: { AntigravityToolNames.canonical($0) },
            activeSessionIdentityPolicy: .providerSession
        )
    }

    public func makeProvider() -> (any BundledSessionProvider)? {
        AntigravityProvider.shared
    }

    // MARK: - ProviderHookNormalizing

    public var hookProviderId: String { "antigravity" }

    public func normalize(
        payload: [String: Any],
        helper: any HookHelperContext
    ) -> HookActionEnvelope? {
        AntigravityHookNormalizer.shared.normalize(payload: payload, helper: helper)
    }
}
