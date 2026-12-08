//
//  BluetoothMeterGlyph.swift
//  DiabetesHbA1cPrediction
//
//  Custom "Bluetooth glucometer" mark for the Glucose toolbar. There is no SF
//  Symbol for the Bluetooth logo or a glucometer, so the Bluetooth rune is drawn
//  as a vector Shape (resolution-independent, tintable) and paired with the "BGM"
//  abbreviation — standard diabetes-field shorthand for Blood Glucose Meter, the
//  counterpart to CGM.
//

import SwiftUI

/// The Bluetooth rune (bind-rune of Hagall + Bjarkan), drawn as a stroked polyline
/// inside the given rect. Normalised from a 24×24 design box.
struct BluetoothRune: Shape {
    func path(in rect: CGRect) -> Path {
        // Classic 6-point Bluetooth polyline in a 24×24 box.
        let box: [(CGFloat, CGFloat)] = [
            (6.5, 6.5),   // left-upper
            (17.5, 17.5), // right-lower tip
            (12, 23),     // bottom of the staff
            (12, 1),      // top of the staff
            (17.5, 6.5),  // right-upper tip
            (6.5, 17.5)   // left-lower
        ]
        func point(_ p: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: rect.minX + (p.0 / 24.0) * rect.width,
                    y: rect.minY + (p.1 / 24.0) * rect.height)
        }
        var path = Path()
        path.move(to: point(box[0]))
        for p in box.dropFirst() { path.addLine(to: point(p)) }
        return path
    }
}

/// Toolbar lockup: the Bluetooth rune followed by "BGM", on a subtly tinted pill
/// that matches the adjacent Sync button's styling.
struct BGMToolbarLabel: View {
    var tint: Color = .indigo

    var body: some View {
        HStack(spacing: 2) {
            BluetoothRune()
                .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .frame(width: 7, height: 13)
            Text("BGM")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(tint)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12))
        .cornerRadius(6.6)
    }
}

#Preview {
    HStack(spacing: 16) {
        BGMToolbarLabel()
        BluetoothRune()
            .stroke(Color.indigo, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            .frame(width: 24, height: 40)
    }
    .padding()
}
