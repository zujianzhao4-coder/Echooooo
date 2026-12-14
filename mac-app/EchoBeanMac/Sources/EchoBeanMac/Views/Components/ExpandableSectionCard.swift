import AppKit
import SwiftUI

struct ExpandableSectionCard<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    var badge: String? = nil
    @Binding var isExpanded: Bool
    var isNested: Bool = false
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var didPushCursor = false

    init(
        _ title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        badge: String? = nil,
        isExpanded: Binding<Bool>,
        isNested: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.badge = badge
        self._isExpanded = isExpanded
        self.isNested = isNested
        self.content = content
    }

    private var cornerRadius: CGFloat {
        isNested ? DesignTokens.Radius.banner : DesignTokens.Radius.card
    }

    private var horizontalPadding: CGFloat {
        isNested ? DesignTokens.Spacing.md : DesignTokens.Spacing.lg
    }

    private var headerVerticalPadding: CGFloat {
        isNested ? 10 : 14
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if let icon, !icon.isEmpty {
                        Image(systemName: icon)
                            .font(.system(size: isNested ? 12 : 14, weight: .semibold))
                            .foregroundStyle(isExpanded ? DesignTokens.Colors.accent : .secondary)
                            .frame(width: isNested ? 16 : 18)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Text(title)
                                .font(isNested ? .caption.weight(.semibold) : .subheadline.weight(.medium))
                                .foregroundStyle(isExpanded ? .primary : .secondary)

                            if let badge, !badge.isEmpty {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(DesignTokens.Colors.accent.opacity(0.11))
                                    .clipShape(Capsule(style: .continuous))
                            }
                        }

                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }

                    Spacer(minLength: DesignTokens.Spacing.sm)

                    Image(systemName: "chevron.right")
                        .font(.system(size: isNested ? 11 : 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85),
                            value: isExpanded
                        )
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, headerVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(isHovering ? 0.045 : 0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovering = hovering
                if hovering {
                    if !didPushCursor {
                        NSCursor.pointingHand.push()
                        didPushCursor = true
                    }
                } else if didPushCursor {
                    NSCursor.pop()
                    didPushCursor = false
                }
            }
            .onDisappear {
                if didPushCursor {
                    NSCursor.pop()
                    didPushCursor = false
                }
                isHovering = false
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                        .padding(.horizontal, horizontalPadding)

                    content()
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, isNested ? DesignTokens.Spacing.md : 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(isNested ? DesignTokens.Colors.subtleSurface : DesignTokens.Colors.cardBackground)
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    isNested ? DesignTokens.Colors.nestedBorder : DesignTokens.Colors.hairlineBorder,
                    lineWidth: DesignTokens.Layout.hairline
                )
        )
    }
}
