import Darwin
import Foundation
import Testing

@testable import SecantCore

@Suite("Worker thread QoS")
struct WorkerThreadQoSTests {
    @Test("GPU3DWorker runs at userInteractive QoS")
    func gpu3DWorkerUsesUserInteractiveQoS() {
        final class Capture: @unchecked Sendable {
            var qosClass: qos_class_t = QOS_CLASS_UNSPECIFIED
            var threadQoS: QualityOfService = .default
        }
        let capture = Capture()
        let done = DispatchSemaphore(value: 0)
        let worker = GPU3DWorker(serve: { false })
        worker.start()
        defer { worker.stop() }

        worker.post {
            capture.qosClass = qos_class_self()
            capture.threadQoS = Thread.current.qualityOfService
            done.signal()
        }
        done.wait()

        #expect(capture.threadQoS == .userInteractive)
        #expect(capture.qosClass == QOS_CLASS_USER_INTERACTIVE)
    }

    @Test("NVMeWorkerPool runs at userInitiated QoS")
    func nvmeWorkerPoolUsesUserInitiatedQoS() {
        final class Capture: @unchecked Sendable {
            var qosClass: qos_class_t = QOS_CLASS_UNSPECIFIED
            var threadQoS: QualityOfService = .default
        }
        let capture = Capture()
        let done = DispatchSemaphore(value: 0)
        let pool = NVMeWorkerPool(threadCount: 1)

        pool.submit {
            capture.qosClass = qos_class_self()
            capture.threadQoS = Thread.current.qualityOfService
            done.signal()
        }
        done.wait()

        #expect(capture.threadQoS == .userInitiated)
        #expect(capture.qosClass == QOS_CLASS_USER_INITIATED)
    }
}
