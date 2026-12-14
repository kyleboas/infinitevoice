import CoreAudioKit

public class AudioUnitFactory: NSObject, AUAudioUnitFactory {
    var auAudioUnit: AUAudioUnit?

    public func beginRequest(with context: NSExtensionContext) {}

    @objc
    public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        let unit = try InfiniteVoiceAudioUnit(componentDescription: componentDescription, options: [])
        auAudioUnit = unit
        return unit
    }
}
