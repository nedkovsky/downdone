import AppKit
import SwiftUI

extension AppThemePreference {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    @MainActor
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    func applyToApplication() {
        guard let app = NSApp else { return }
        let target = nsAppearance
        app.appearance = target
        // Сбрасываем возможный закреплённый appearance на окнах, чтобы
        // переключение обратно на «Системную» (nil) срабатывало мгновенно.
        for window in app.windows {
            if window.appearance != nil {
                window.appearance = nil
            }
        }
    }
}

/// Палитра Bento v5: чёрная подложка в тёмной теме, светло-серая (#D8D8D8) в светлой + контрастные карточки.
struct BentoPalette {
    let colorScheme: ColorScheme

    static let cardRadius: CGFloat = 12
    static let miniCardRadius: CGFloat = 8.5
    static let gridGap: CGFloat = 3

    var canvas: Color {
        colorScheme == .dark
            ? .black
            : Color(red: 0xD8 / 255, green: 0xD8 / 255, blue: 0xD8 / 255)
    }

    var canvasNSColor: NSColor {
        colorScheme == .dark
            ? .black
            : NSColor(srgbRed: 0xD8 / 255, green: 0xD8 / 255, blue: 0xD8 / 255, alpha: 1)
    }

    var card: Color {
        colorScheme == .dark
            ? Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255)
            : .white
    }

    var ink: Color {
        colorScheme == .dark
            ? Color(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255)
            : Color(red: 0x17 / 255, green: 0x17 / 255, blue: 0x17 / 255)
    }

    var muted: Color {
        colorScheme == .dark
            ? Color(red: 0xA1 / 255, green: 0xA1 / 255, blue: 0xA6 / 255)
            : Color(red: 0x77 / 255, green: 0x77 / 255, blue: 0x77 / 255)
    }

    var soft: Color {
        colorScheme == .dark
            ? Color(red: 0x2C / 255, green: 0x2C / 255, blue: 0x2E / 255)
            : Color(red: 0xF0 / 255, green: 0xF0 / 255, blue: 0xF0 / 255)
    }

    var softHover: Color {
        colorScheme == .dark
            ? Color(red: 0x36 / 255, green: 0x36 / 255, blue: 0x39 / 255)
            : Color(red: 0xE5 / 255, green: 0xE5 / 255, blue: 0xE7 / 255)
    }

    var line: Color {
        colorScheme == .dark
            ? Color(red: 0x38 / 255, green: 0x38 / 255, blue: 0x3A / 255)
            : Color(red: 0xE9 / 255, green: 0xE9 / 255, blue: 0xE9 / 255)
    }

    var headerText: Color {
        colorScheme == .dark ? Color(white: 0.67) : Color(white: 0.25)
    }

    var headerHover: Color {
        colorScheme == .dark ? Color(white: 0.14) : Color.black.opacity(0.08)
    }

    var green: Color {
        Color(red: 0x42 / 255, green: 0xA6 / 255, blue: 0x6D / 255)
    }

    var orange: Color {
        Color(red: 0xFF / 255, green: 0x96 / 255, blue: 0x37 / 255)
    }

    var red: Color {
        Color(red: 0xDC / 255, green: 0x66 / 255, blue: 0x66 / 255)
    }
}

/// Статусная точка 6×6 pt.
struct BentoStatusDot: View {
    let color: Color
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }
}

/// Круглый чип-подложка под иконку (34 pt в обычном режиме, 28 pt в мини).
struct BentoIconChip: View {
    let systemImage: String
    let palette: BentoPalette
    var size: CGFloat = 34
    var iconSize: CGFloat = 15

    var body: some View {
        ZStack {
            Circle()
                .fill(palette.soft)
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(palette.ink)
        }
        .frame(width: size, height: size)
    }
}

/// Круглая иконка-кнопка в заголовках карточек и строках загрузок.
struct BentoRoundButton: View {
    let systemImage: String
    let help: String
    let palette: BentoPalette
    var size: CGFloat = 30
    var iconSize: CGFloat = 13
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(isHovering && !disabled ? palette.softHover : palette.soft)
                Image(systemName: systemImage)
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(disabled ? palette.muted.opacity(0.5) : palette.ink)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// Кнопка перехода на уровень глубже внутри приложения (вместо внешней стрелки ↗).
struct BentoDrillDownButton: View {
    let help: String
    let palette: BentoPalette
    var size: CGFloat = 28
    var iconSize: CGFloat = 11.5
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            BentoDrillDownGlyph(
                palette: palette,
                size: size,
                iconSize: iconSize,
                isHovering: isHovering
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// Визуальный бейдж перехода на уровень глубже (для карточек, кликабельных целиком).
struct BentoDrillDownGlyph: View {
    let palette: BentoPalette
    var size: CGFloat = 24
    var iconSize: CGFloat = 11
    var isHovering: Bool = false

    var body: some View {
        let radius: CGFloat = size >= 28 ? 8 : 7
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(isHovering ? palette.softHover : palette.soft)
            Image(systemName: "chevron.right")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(isHovering ? palette.ink : palette.muted)
                .offset(x: 0.5)
        }
        .frame(width: size, height: size)
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Кликабельная полоса заголовка Bento-карточки (заголовок + счётчик + стрелка).
/// Переход срабатывает по всей ширине полосы, при ховере подсвечивается только стрелка.
struct BentoCardHeaderLink: View {
    let title: String
    var count: Int? = nil
    let help: String
    let palette: BentoPalette
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 19, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(palette.ink)

                if let count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.muted)
                        .monospacedDigit()
                }

                Spacer(minLength: 4)

                BentoDrillDownGlyph(
                    palette: palette,
                    size: 24,
                    iconSize: 11,
                    isHovering: isHovering
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// Кнопка-пилюля в стиле Bento.
struct BentoPillButton: View {
    let title: String
    var dotColor: Color? = nil
    var systemImage: String? = nil
    var providerID: ProviderID? = nil
    let palette: BentoPalette
    var compact: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let dotColor {
                    BentoStatusDot(color: dotColor)
                }
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 11 : 12, weight: .medium))
                        .foregroundStyle(palette.ink)
                }
                if let providerID {
                    ProviderIcon(providerID: providerID, size: compact ? 14 : 16)
                }
                Text(title)
                    .font(.system(size: compact ? 11 : 12, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, compact ? 9 : 10)
            .padding(.vertical, compact ? 5 : 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovering ? palette.softHover : palette.soft)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// Flow-раскладка с переносом пилюль по строкам (для карточки «Хранилища»).
struct BentoFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            maxUsedWidth = max(maxUsedWidth, min(maxWidth, x - spacing))
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxUsedWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height)
            )
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// Two rows of storage buttons, reserving space for the final More button on overflow.
struct BentoTwoRowStorageLayout: Layout {
    var spacing: CGFloat = 6

    private func positions(_ subviews: Subviews, width: CGFloat) -> ([(Int, CGRect)], CGFloat) {
        guard subviews.count > 1, width > 0 else { return ([], 0) }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let last = sizes.count - 1
        let rowHeight = sizes.map(\.height).max() ?? 0
        func arrange(_ indices: [Int]) -> [(Int, CGRect)]? {
            var result: [(Int, CGRect)] = []
            var x: CGFloat = 0
            var row = 0
            for index in indices {
                let itemWidth = min(sizes[index].width, width)
                if x > 0 && x + itemWidth > width { row += 1; x = 0 }
                if row >= 2 { return nil }
                result.append((index, CGRect(x: x, y: CGFloat(row) * (rowHeight + spacing), width: itemWidth, height: sizes[index].height)))
                x += itemWidth + spacing
            }
            return result
        }
        let items = Array(0..<last)
        if let fit = arrange(items) { return (fit, rowHeight * 2 + spacing) }
        for count in stride(from: last - 1, through: 0, by: -1) {
            if let fit = arrange(Array(items.prefix(count)) + [last]) { return (fit, rowHeight * 2 + spacing) }
        }
        return ([], rowHeight * 2 + spacing)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        let (_, height) = positions(subviews, width: width)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (placed, _) = positions(subviews, width: bounds.width)
        let byIndex = Dictionary(uniqueKeysWithValues: placed)
        for index in subviews.indices {
            guard let rect = byIndex[index] else {
                subviews[index].place(at: CGPoint(x: bounds.maxX + 1000, y: bounds.maxY + 1000), proposal: .zero)
                continue
            }
            subviews[index].place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY), proposal: ProposedViewSize(width: rect.width, height: rect.height))
        }
    }
}

/// Однострочная раскладка: размещает только те элементы, которые целиком помещаются по ширине.
struct BentoSingleRowFittingLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var height: CGFloat = 0
        for subview in subviews {
            height = max(height, subview.sizeThatFits(.unspecified).height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var overflow = false

        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if !overflow, index == 0 {
                let width = min(size.width, bounds.width)
                let y = bounds.midY - size.height / 2
                subview.place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: width, height: size.height)
                )
                x += width + spacing
            } else if !overflow, x + size.width <= bounds.maxX {
                let y = bounds.midY - size.height / 2
                subview.place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                x += size.width + spacing
            } else {
                overflow = true
                subview.place(
                    at: CGPoint(x: bounds.maxX + 1000, y: bounds.minY),
                    proposal: ProposedViewSize(width: 0, height: 0)
                )
            }
        }
    }
}

/// Настраивает NSWindow под Bento-каркас и отдаёт ссылку на окно для переключения мини-режима.
struct BentoWindowAccessor: NSViewRepresentable {
    let backgroundColor: NSColor
    let onWindowResolved: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowObservingNSView()
        view.windowBackgroundColor = backgroundColor
        view.onWindowResolved = onWindowResolved
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let observing = nsView as? WindowObservingNSView {
            observing.windowBackgroundColor = backgroundColor
            observing.onWindowResolved = onWindowResolved
            if let window = observing.window {
                observing.configure(window)
            }
        }
    }

    private final class WindowObservingNSView: NSView {
        var windowBackgroundColor: NSColor = .black
        var onWindowResolved: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                configure(window)
            }
        }

        func configure(_ window: NSWindow) {
            if window.appearance != nil {
                window.appearance = nil
            }
            window.backgroundColor = windowBackgroundColor
            window.isOpaque = true
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            onWindowResolved?(window)
        }
    }
}
