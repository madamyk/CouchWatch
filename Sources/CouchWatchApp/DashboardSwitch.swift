import SwiftUI

struct DashboardSwitch<Option: Hashable, Content: View>: View {
    let options: [Option]
    @Binding var selection: Option
    let foreground: Color
    let highlight: Color
    var inactive: Color = .secondary
    var background: Color = Color.primary.opacity(0.065)
    @ViewBuilder let label: (Option) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let current = selection == option
                Button { selection = option } label: {
                    label(option)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .foregroundStyle(current ? foreground : inactive)
                        .contentShape(Rectangle())
                        .background {
                            if current {
                                RoundedRectangle(cornerRadius: 9).fill(highlight)
                                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(foreground.opacity(0.18)) }
                                    .matchedGeometryEffect(id: "selection", in: indicator)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(current ? .isSelected : [])
            }
        }
        .padding(4)
        .background(background, in: RoundedRectangle(cornerRadius: 13))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selection)
    }
}
