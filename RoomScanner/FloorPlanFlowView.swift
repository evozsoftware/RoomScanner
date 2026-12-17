import RoomPlan
import SwiftUI

/// Full-screen RoomPlan capture: scan with RoomPlan's live outline, tap Done, check the processed
/// 3D room, then open the floor plan with all measurements.
struct FloorPlanFlowView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = FloorPlanSession()
    @State private var showResult = false

    var body: some View {
        ZStack {
            FloorPlanCaptureView(session: session)
                .ignoresSafeArea()

            VStack {
                HStack {
                    Button("Cancel") {
                        session.cancel()
                        dismiss()
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    switch session.state {
                    case .capturing:
                        Button("Done") { session.finishScanning() }
                            .buttonStyle(.borderedProminent)
                    case .processing:
                        ProgressView()
                            .padding(10)
                            .background(.regularMaterial, in: Capsule())
                    case .finished:
                        Button {
                            showResult = true
                        } label: {
                            Label("Floor plan", systemImage: "square.split.bottomrightquarter")
                        }
                        .buttonStyle(.borderedProminent)
                    case .failed:
                        EmptyView()
                    }
                }
                .controlSize(.large)
                .padding()

                Spacer()

                hint
                    .padding()
            }
        }
        .fullScreenCover(isPresented: $showResult) {
            if let room = session.room {
                FloorPlanResultView(room: room) {
                    showResult = false
                    dismiss()
                }
            }
        }
    }

    private var hint: some View {
        Text(hintText)
            .font(.footnote)
            .multilineTextAlignment(.center)
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var hintText: String {
        switch session.state {
        case .capturing:
            return "Pan slowly across every wall, door, and window. RoomPlan draws the outline as it finds them. "
                + "Tap Done when the room is complete."
        case .processing:
            return "Building the room model…"
        case .finished:
            return "Check the 3D room, then open the floor plan for sizes, area, and export."
        case .failed(let message):
            return "RoomPlan could not finish the room: \(message) Tap Cancel and try again with more light and slower moves."
        }
    }
}
