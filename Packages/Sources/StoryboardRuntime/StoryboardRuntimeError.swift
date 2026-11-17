/// What can go wrong while setting up or drawing a storyboard.
///
/// Shared by the runtime and the editor's renderer, which keeps its old
/// `RendererError` name as an alias.
public enum StoryboardRuntimeError: Error, CustomStringConvertible {
    case commandQueueCreationFailed
    case shaderLibraryUnavailable
    case shaderCompilationFailed(String)
    case missingShaderFunction(String)
    case pipelineCreationFailed(String)
    case samplerCreationFailed
    case bufferAllocationFailed
    case textureAllocationFailed
    case imageDecodingFailed

    public var description: String {
        switch self {
        case .commandQueueCreationFailed:
            "Could not create a Metal command queue."
        case .shaderLibraryUnavailable:
            "Could not find Shaders.metal in the renderer's resource bundle."
        case let .shaderCompilationFailed(reason):
            "Shader compilation failed: \(reason)"
        case let .missingShaderFunction(name):
            "Shader function '\(name)' is missing from the library."
        case let .pipelineCreationFailed(label):
            "Could not create the '\(label)' render pipeline state."
        case .samplerCreationFailed:
            "Could not create the texture sampler."
        case .bufferAllocationFailed:
            "Could not allocate a Metal buffer."
        case .textureAllocationFailed:
            "Could not allocate the sprite texture array."
        case .imageDecodingFailed:
            "Could not decode a sprite image."
        }
    }
}
