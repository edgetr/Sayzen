import CoreML
import Foundation
import IOKit
import WhisperKit

/// Where Whisper's audio encoder runs. The encoder is most of a transcription's time: on an M4 Max, Large v3 Turbo
/// took 0.8–1.2 s per sentence on the Neural Engine and 0.36 s on the GPU, so a sentence came back in 0.55 s instead
/// of about 1 s. Macs with a large GPU (16 cores or more: the Pro, Max and Ultra chips) use it; the others keep
/// WhisperKit's default, the Neural Engine, where a small GPU is not expected to be faster. The text decoder stays
/// on the Neural Engine either way.
enum WhisperComputePolicy {
    static let largeGPUCores = 16

    static func options(gpuCores: Int? = gpuCoreCount()) -> ModelComputeOptions {
        usesGPUEncoder(gpuCores: gpuCores) ? ModelComputeOptions(audioEncoderCompute: .cpuAndGPU) : ModelComputeOptions()
    }

    static func usesGPUEncoder(gpuCores: Int?) -> Bool { (gpuCores ?? 0) >= largeGPUCores }

    /// The number of GPU cores Apple silicon reports, or nil when it can't be read.
    static func gpuCoreCount() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (value as? NSNumber)?.intValue
    }
}
