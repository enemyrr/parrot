import AppKit

/// The waveform mark, once, for everywhere it appears — the menu bar, the
/// settings sidebar, About and onboarding. Same shape as the app icon.
///
/// Inlined as SVG source rather than an asset: keeping it here means the
/// executable has no resource bundle to install alongside it, which is what
/// makes `parrot` a single file you can drop on `$PATH`.
enum ParrotGlyph {
    static let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
    viewBox="0 0 24 24" fill="black">\
    <rect x="2.0" y="9.5" width="2.8" height="5" rx="1.4"/>\
    <rect x="6.3" y="5.0" width="2.8" height="14" rx="1.4"/>\
    <rect x="10.6" y="2.0" width="2.8" height="20" rx="1.4"/>\
    <rect x="14.9" y="7.5" width="2.8" height="9" rx="1.4"/>\
    <rect x="19.2" y="5.5" width="2.8" height="13" rx="1.4"/>\
    </svg>
    """

    /// `template: true` lets the menu bar tint it for light/dark and for the
    /// highlighted state; the About pane wants it tinted too, so it is the
    /// default rather than the exception.
    static func image(size: CGFloat, template: Bool = true) -> NSImage? {
        guard let data = svg.data(using: .utf8), let image = NSImage(data: data) else { return nil }
        image.size = NSSize(width: size, height: size)
        image.isTemplate = template
        return image
    }
}
