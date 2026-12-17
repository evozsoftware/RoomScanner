import SwiftUI

/// Instructions and result of the measuring tool, shown in the result panel while it is on.
struct MeasurementBar: View {
    let measurement: ScanMeasurement
    let onClear: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "ruler")
                .foregroundStyle(.yellow)
            if let distance = measurement.distance,
               let horizontal = measurement.horizontal,
               let vertical = measurement.vertical {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ScanMeasurement.format(distance))
                        .font(.headline)
                    Text("Horizontal \(ScanMeasurement.format(horizontal)) · height \(ScanMeasurement.format(vertical))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .monospacedDigit()
            } else {
                Text(measurement.isEmpty ? "Tap the scan to place the first point." : "Tap a second point.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !measurement.isEmpty {
                Button("Clear", action: onClear)
                    .font(.subheadline)
            }
        }
    }
}
