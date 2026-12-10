import Foundation
import SoundAnalysis
import Synchronization

/// Native sound classification returns proposals only. A caller decides when
/// to commit, edit or discard them; analysis never mutates an editor project.
public enum AudioSourceClassifier {
    public static func proposals(in file: URL) async throws -> [String] {
        try await Session(file: file).run()
    }

    private actor Session {
        let analyzer: SNAudioFileAnalyzer

        init(file: URL) throws { analyzer = try SNAudioFileAnalyzer(url: file) }

        func run() async throws -> [String] {
            try Task.checkCancellation()
            let observer = Observer()
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            try analyzer.add(request, withObserver: observer)
            return try await withTaskCancellationHandler {
                let completed = await analyzer.analyze()
                try Task.checkCancellation()
                return try observer.result(completed: completed)
            } onCancel: {
                Task { await self.cancel() }
            }
        }

        func cancel() { analyzer.cancelAnalysis() }
    }

    final class Observer: NSObject, SNResultsObserving {
        struct State { var classifications: [String: Double] = [:]; var error: (any Error)? }
        let state = Mutex(State())

        func request(_ request: any SNRequest, didProduce result: any SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            state.withLock { state in
                for classification in result.classifications where classification.confidence >= 0.5 {
                    state.classifications[classification.identifier] = max(
                        state.classifications[classification.identifier] ?? 0, classification.confidence)
                }
            }
        }

        func request(_ request: any SNRequest, didFailWithError error: any Error) {
            state.withLock { $0.error = error }
        }

        func result(completed: Bool) throws -> [String] {
            try state.withLock { state in
                if let error = state.error { throw error }
                guard completed else { throw CancellationError() }
                return state.classifications.sorted {
                    $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
                }.map { $0.key.replacingOccurrences(of: "_", with: " ") }
            }
        }
    }
}
