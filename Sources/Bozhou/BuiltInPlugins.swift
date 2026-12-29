import BozhouExtensions

/// The app's only vendor-specific composition point.
@MainActor
enum BuiltInPlugins {
    static func register(in registry: PluginRegistry) throws {
        // Register bundled plugins here. The public app ships without any providers.
    }
}
