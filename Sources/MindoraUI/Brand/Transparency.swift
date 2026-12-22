import SwiftUI

extension EnvironmentValues {
    /// Solid instead of glass: the system's Reduce transparency, or Mindora's own setting
    /// (`shell.reduceTransparency`, Settings → General). Views read this, not the system value,
    /// which can't be overridden; `transparencyRoot` sets it at each window's root.
    @Entry var reduceTransparency = false
}

extension View {
    /// Sets `reduceTransparency` for everything inside: on when the system or Mindora asks.
    func transparencyRoot(_ setting: Bool) -> some View {
        modifier(TransparencyRoot(setting: setting))
    }

    /// `.glass` (or `.glassProminent`), or the solid `.bordered` styles while transparency is reduced.
    func adaptiveGlassButton(prominent: Bool = false) -> some View {
        modifier(AdaptiveGlassButton(prominent: prominent))
    }
}

private struct TransparencyRoot: ViewModifier {
    let setting: Bool
    @Environment(\.accessibilityReduceTransparency) private var system

    func body(content: Content) -> some View {
        content.environment(\.reduceTransparency, setting || system)
    }
}

private struct AdaptiveGlassButton: ViewModifier {
    let prominent: Bool
    @Environment(\.reduceTransparency) private var reduce

    func body(content: Content) -> some View {
        if reduce {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        } else {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        }
    }
}

/// A glass button body from a primitive style, or the bordered one while transparency is reduced.
struct AdaptiveGlassBody: View {
    let configuration: PrimitiveButtonStyleConfiguration
    var prominent = false
    @Environment(\.reduceTransparency) private var reduce

    var body: some View {
        if reduce {
            if prominent {
                BorderedProminentButtonStyle().makeBody(configuration: configuration)
            } else {
                BorderedButtonStyle().makeBody(configuration: configuration)
            }
        } else if prominent {
            GlassProminentButtonStyle().makeBody(configuration: configuration)
        } else {
            GlassButtonStyle().makeBody(configuration: configuration)
        }
    }
}
