import SwiftUI

struct GamedayStripeBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    let blue: Color
    let orange: Color

    var body: some View {
        GeometryReader { proxy in
            let wideBandWidth = max(120.0, proxy.size.width * 0.32)

            ZStack {
                colorScheme == .dark ? Color.black : Color.white

                HStack(spacing: 0) {
                    Rectangle()
                        .fill(blue)
                        .frame(width: wideBandWidth)

                    Rectangle()
                        .fill(orange)
                        .frame(width: wideBandWidth / 4)
                }
                .frame(height: max(proxy.size.height * 1.65, 1_200))
                .rotationEffect(.degrees(20))
                .position(x: proxy.size.width * 0.66, y: proxy.size.height / 2)

                // Preserve the color treatment while keeping native text legible.
                (colorScheme == .dark ? Color.black : Color.white)
                    .opacity(colorScheme == .dark ? 0.5 : 0.56)
            }
            .clipped()
        }
    }
}

private struct GamedayStripeBackgroundModifier: ViewModifier {
    @EnvironmentObject private var theme: MetsGameTheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if theme.isMetsGameToday {
            content
                .scrollContentBackground(.hidden)
                .background {
                    GamedayStripeBackground(blue: theme.gamedayBlue, orange: theme.gamedayOrange)
                        .ignoresSafeArea()
                }
        } else {
            content
        }
    }
}

extension View {
    func gamedayStripeBackground() -> some View {
        modifier(GamedayStripeBackgroundModifier())
    }
}
