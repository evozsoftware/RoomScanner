import RoomPlan
import SwiftUI
import UIKit

enum FloorPlanCapture {
    /// RoomPlan needs a LiDAR device.
    static var isSupported: Bool { RoomCaptureSession.isSupported }
}

/// One RoomPlan capture: running until the user taps Done, then RoomPlan processes the data and
/// presents the final room, which ends up in `room`.
@MainActor
final class FloorPlanSession: ObservableObject {
    enum State: Equatable {
        case capturing
        case processing
        case finished
        case failed(String)
    }

    @Published private(set) var state: State = .capturing
    @Published private(set) var room: CapturedRoom?
    fileprivate weak var controller: FloorPlanCaptureController?

    /// Ends scanning; RoomPlan then builds and shows the final room.
    func finishScanning() {
        guard state == .capturing else { return }
        state = .processing
        controller?.stop()
    }

    func cancel() {
        controller?.stop()
    }

    fileprivate func didFinish(_ room: CapturedRoom) {
        self.room = room
        state = .finished
    }

    fileprivate func didFail(_ message: String) {
        state = .failed(message)
    }
}

/// Hosts RoomPlan's RoomCaptureView. A view controller is the delegate because
/// RoomCaptureViewDelegate requires NSCoding, which UIViewController already provides.
final class FloorPlanCaptureController: UIViewController, RoomCaptureViewDelegate {
    var session: FloorPlanSession?
    private var roomCaptureView: RoomCaptureView?
    private var isRunning = false

    override func viewDidLoad() {
        super.viewDidLoad()
        let captureView = RoomCaptureView(frame: view.bounds)
        captureView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        captureView.delegate = self
        view.addSubview(captureView)
        roomCaptureView = captureView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isRunning, session?.state == .capturing else { return }
        isRunning = true
        roomCaptureView?.captureSession.run(configuration: RoomCaptureSession.Configuration())
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stop()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        roomCaptureView?.captureSession.stop()
    }

    // MARK: - RoomCaptureViewDelegate

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
        true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        if let error {
            session?.didFail(error.localizedDescription)
        } else {
            session?.didFinish(processedResult)
        }
    }
}

/// SwiftUI wrapper for the RoomPlan capture screen.
struct FloorPlanCaptureView: UIViewControllerRepresentable {
    let session: FloorPlanSession

    func makeUIViewController(context: Context) -> FloorPlanCaptureController {
        let controller = FloorPlanCaptureController()
        controller.session = session
        session.controller = controller
        return controller
    }

    func updateUIViewController(_ controller: FloorPlanCaptureController, context: Context) {}
}
