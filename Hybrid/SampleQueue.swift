import Foundation
import AVFoundation

// AVAssetReader is sequential. Let one worker own the cursor and keep a
// bounded number of decoded, IOSurface-backed samples for the consumer.
// Timestamp selection stays in Camera, including skipped and held frames.
final class SampleQueue {
    private let condition = NSCondition()
    private let finished = DispatchGroup()
    private var samples = [CMSampleBuffer]()
    private var stopping = false
    private var ended = false
    private(set) var stalls = 0
    private(set) var waitNanos: UInt64 = 0

    init(_ output: AVAssetReaderTrackOutput, depth: Int) {
        precondition((1...8).contains(depth))
        DispatchQueue(label: "hybrid.decoder", qos: .userInitiated).async(group: finished) { [self] in
            condition.lock()
            while true {
                while !stopping && samples.count == depth { condition.wait() }
                if stopping { break }
                condition.unlock()
                let next = autoreleasepool { output.copyNextSampleBuffer() }
                condition.lock()
                guard let next else { break }
                samples.append(next)
                condition.signal()
            }
            ended = true
            condition.broadcast()
            condition.unlock()
        }
    }

    func next() -> CMSampleBuffer? {
        condition.lock()
        defer { condition.unlock() }
        if samples.isEmpty && !ended {
            stalls += 1
            let start = DispatchTime.now().uptimeNanoseconds
            while samples.isEmpty && !ended { condition.wait() }
            waitNanos += DispatchTime.now().uptimeNanoseconds - start
        }
        if samples.isEmpty { return nil }
        let sample = samples.removeFirst()
        condition.signal()
        return sample
    }

    // The camera owns the reader. Wake a full queue and join the producer
    // before cancelling the reader or replacing an insert after a seek.
    func stop() {
        condition.lock()
        stopping = true
        condition.broadcast()
        condition.unlock()
        finished.wait()
    }
}
