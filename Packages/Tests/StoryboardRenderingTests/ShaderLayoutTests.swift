import Metal
import StoryboardShaderTypes
import Testing
import simd

@testable import StoryboardRendering

/// The editor's overlay shader source must compile and expose its entry points.
/// The sprite shaders and their layout tests live in StoryboardRuntimeTests.
@Suite("Shader layout")
struct ShaderLayoutTests {
    @Test("the shader source compiles and exposes every entry point")
    func shaderSourceCompiles() throws {
        let device = try #require(
            MTLCreateSystemDefaultDevice(),
            "no Metal device available on this machine",
        )
        let url = try #require(
            Bundle.module.url(forResource: "Shaders", withExtension: "metal"),
            "Shaders.metal is missing from the test bundle",
        )

        let source = try String(contentsOf: url, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)

        for name in [
            "overlayQuadVertex", "overlayQuadFragment", "sliderBodyVertex", "sliderBodyFragment",
            "compositeVertex", "compositeFragment",
        ] {
            #expect(library.makeFunction(name: name) != nil, "\(name) is not in the compiled library")
        }
    }
}
