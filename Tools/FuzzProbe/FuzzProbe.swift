import Foundation
import RealityKit

/// One process exercises valid -> candidate -> valid through the shared loader.
/// The Python parent enforces budgets and classifies process failures.
@main
struct FuzzProbe {
    enum VerificationError: Error {
        case nonfiniteTransform
        case importedCamera
    }

    static func emit(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    @MainActor
    static func attempt(_ url: URL, phase: String) async throws -> [String: Any] {
        emit("FUZZ_PHASE " + phase)
        let entity = try await loadViewerEntity(from: url) { emit("FUZZ_STAGE " + String(describing: $0)) }
        var stack = [entity]
        while let node = stack.popLast() {
            let matrix = node.transform.matrix
            for column in [matrix.columns.0, matrix.columns.1, matrix.columns.2, matrix.columns.3] {
                guard (0..<4).allSatisfy({ column[$0].isFinite }) else {
                    throw VerificationError.nonfiniteTransform
                }
            }
            guard !node.components.has(PerspectiveCameraComponent.self),
                  !node.components.has(OrthographicCameraComponent.self) else {
                throw VerificationError.importedCamera
            }
            stack.append(contentsOf: node.children)
        }
        let extent = entity.visualBounds(relativeTo: nil).extents
        return ["loaded": true, "has_geometry": extent.x.isFinite && extent.y.isFinite
                && extent.z.isFinite && max(extent.x, max(extent.y, extent.z)) > 0]
    }

    static func main() async {
        guard CommandLine.arguments.count == 3 else {
            emit("Usage: FuzzProbe <valid-control.glb> <candidate.glb>")
            exit(2)
        }
        let control = URL(fileURLWithPath: CommandLine.arguments[1])
        let candidate = URL(fileURLWithPath: CommandLine.arguments[2])
        do {
            let before = try await attempt(control, phase: "control_before")
            guard before["has_geometry"] as? Bool == true else {
                throw ViewerModelError.invalidModel("Control did not produce geometry")
            }
            let result: [String: Any]
            do {
                result = try await attempt(candidate, phase: "case")
            } catch let failure as VerificationError {
                emit("FUZZ_VERIFICATION_FAILURE " + String(describing: failure))
                exit(1)
            } catch {
                result = ["loaded": false, "error": error.localizedDescription]
            }
            let after = try await attempt(control, phase: "control_after")
            guard after["has_geometry"] as? Bool == true else {
                throw ViewerModelError.invalidModel("Recovery control did not produce geometry")
            }
            let report: [String: Any] = ["case": result, "recovery_passed": true]
            let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            emit("FUZZ_RESULT " + String(decoding: json, as: UTF8.self))
        } catch {
            emit("FUZZ_CONTROL_FAILURE " + error.localizedDescription)
            exit(1)
        }
    }
}
