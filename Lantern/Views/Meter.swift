import SwiftUI

/// A level meter: RMS as the bar, peak as a white line, −60…0 dBFS.
struct Meter: View {
    let peak: Float
    let rms: Float

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 3).fill(.black.opacity(0.85))
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(stops: [.init(color: .green, location: 0), .init(color: .green, location: 0.7),
                                                 .init(color: .yellow, location: 0.88), .init(color: .red, location: 1)],
                                         startPoint: .bottom, endPoint: .top))
                    .mask(alignment: .bottom) {
                        Rectangle().frame(height: g.size.height * Self.level(rms))
                    }
                Rectangle().fill(.white)
                    .frame(height: 2)
                    .offset(y: -g.size.height * Self.level(peak) + 1)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement()
        .accessibilityLabel("Level")
        .accessibilityValue(String(format: "%.0f dB", peak))
    }

    /// −60…0 dBFS → 0…1.
    static func level(_ db: Float) -> CGFloat { CGFloat(min(max((db + 60) / 60, 0), 1)) }
}
