import Metal
import StoryboardShaderTypes
import Testing

@testable import StoryboardRuntime

/// `SpriteShaderSource` declares its own copies of `Uniforms` and `SpriteInstance`
/// because it is compiled at runtime, where no header search path exists. If
/// those drift from `ShaderTypes.h`, the GPU reads the instance buffer at the
/// wrong offsets and sprites render as garbage with no error anywhere.
///
/// The sprite shaders ship as a Swift string, so nothing at build time checks
/// that they compile. A typo would only show up as a thrown error on the first
/// frame of a host that never ran this code.
@Suite("Sprite shader source")
struct SpriteShaderSourceTests {
    @Test("the source compiles and exposes the sprite entry points")
    func compilesWithEntryPoints() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device available on this machine")
        let library = try device.makeLibrary(source: SpriteShaderSource.source, options: nil)

        #expect(library.makeFunction(name: "spriteVertex") != nil)
        #expect(library.makeFunction(name: "spriteFragment") != nil)
    }

    @Test("the source is self-contained: no header include, structs inline")
    func selfContained() {
        // Runtime compilation has no header search path.
        #expect(!SpriteShaderSource.source.contains("#include \"ShaderTypes.h\""))
        #expect(SpriteShaderSource.source.contains("struct SpriteInstance"))
        #expect(SpriteShaderSource.source.contains("struct Uniforms"))
    }

    @Test("the convenience initialiser builds a pass from the embedded source")
    func passFromEmbeddedSource() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device available on this machine")
        _ = try StoryboardSpritePass(device: device, pixelFormat: .bgra8Unorm, framesInFlight: 3)
    }

    @Test("SpriteInstance matches the layout the shader expects")
    func spriteInstanceLayout() {
        // position: float2 @ 0, halfSize: float2 @ 8, anchor: float2 @ 16,
        // rotation: float @ 24, textureIndex: uint @ 28, color: float4 @ 32,
        // uvRect: float4 @ 48 (float4 forces 16-byte alignment).
        #expect(MemoryLayout<SpriteInstance>.size == 64)
        #expect(MemoryLayout<SpriteInstance>.stride == 64)
        #expect(MemoryLayout<SpriteInstance>.alignment == 16)

        #expect(MemoryLayout<SpriteInstance>.offset(of: \.position) == 0)
        #expect(MemoryLayout<SpriteInstance>.offset(of: \.halfSize) == 8)
        #expect(MemoryLayout<SpriteInstance>.offset(of: \.anchor) == 16)
        #expect(MemoryLayout<SpriteInstance>.offset(of: \.rotation) == 24)
        #expect(MemoryLayout<SpriteInstance>.offset(of: \.textureIndex) == 28)
        #expect(MemoryLayout<SpriteInstance>.offset(of: \.color) == 32)
        #expect(MemoryLayout<SpriteInstance>.offset(of: \.uvRect) == 48)
    }

    @Test("Uniforms holds a single 4x4 matrix")
    func uniformsLayout() {
        #expect(MemoryLayout<Uniforms>.size == 64)
        #expect(MemoryLayout<Uniforms>.alignment == 16)
        #expect(MemoryLayout<Uniforms>.offset(of: \.projection) == 0)
    }

    @Test("buffer indices match the shader's attribute numbers")
    func bufferIndices() {
        #expect(BufferIndexInstances.rawValue == 0)
        #expect(BufferIndexUniforms.rawValue == 1)
    }
}
