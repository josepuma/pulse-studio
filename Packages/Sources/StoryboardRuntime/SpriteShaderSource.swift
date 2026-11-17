/// The sprite shaders, as source the host compiles at runtime.
///
/// A Swift string rather than a `.metal` resource: SwiftPM does not compile
/// Metal, and a resource bundle lookup inside a dependency is fragile in an
/// Xcode or iOS host. The editor's overlay shaders stay in its own
/// `Shaders.metal`; this is the only copy of the sprite ones.
public enum SpriteShaderSource {
    /// Metal source defining `spriteVertex` and `spriteFragment`.
    public static let source = #"""
#include <metal_stdlib>

using namespace metal;

// Mirrors ShaderTypes.h: declared inline because this source is compiled at
// runtime, where no header search path exists. ShaderLayoutTests asserts the
// layouts stay in step.

typedef enum BufferIndex {
    BufferIndexInstances = 0,
    BufferIndexUniforms  = 1,
} BufferIndex;

struct Uniforms {
    float4x4 projection;
};

struct SpriteInstance {
    float2 position;
    float2 halfSize;
    float2 anchor;
    float rotation;
    uint textureIndex;
    float4 color;
    float4 uvRect;
};

struct RasterizerData {
    float4 position [[position]];
    float2 texCoord;
    float4 color;
    uint textureIndex;
};

/// Unit quad corners in a Y-down space, matching osu! storyboard coordinates
/// where y grows towards the bottom of the screen.
/// Two triangles: 0-1-2 and 2-1-3.
constant float2 kQuadCorners[4] = {
    float2(-1.0, -1.0),  // top-left
    float2( 1.0, -1.0),  // top-right
    float2(-1.0,  1.0),  // bottom-left
    float2( 1.0,  1.0),  // bottom-right
};

/// Normalised texture coordinates for those corners. Both axes run in the same
/// direction as the quad, so the image is upright in a Y-down space.
constant float2 kQuadUVs[4] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 1.0),
};

constant ushort kTriangleIndices[6] = { 0, 1, 2, 2, 1, 3 };

vertex RasterizerData spriteVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant SpriteInstance *instances [[buffer(BufferIndexInstances)]],
    constant Uniforms &uniforms [[buffer(BufferIndexUniforms)]])
{
    const SpriteInstance sprite = instances[instanceID];

    const ushort corner = kTriangleIndices[vertexID];
    const float2 unit = kQuadCorners[corner];

    // Scale by half-extent. A negative component mirrors the quad, which also
    // reverses winding — culling stays disabled so both faces draw. Because the
    // quad is centred on the box, this flips the image IN PLACE.
    float2 local = unit * sprite.halfSize;

    // Shift the quad so its anchor sits on the origin. Doing this here, after
    // scaling and before rotation, is what keeps a scaling sprite pinned to its
    // origin: computing the offset on the CPU from an already-scaled size makes
    // it grow with the sprite and drift away.
    //
    // The offset uses the UNSIGNED half-extent. osu! flips a sprite inside its
    // own box: the box stays where origin plus position put it and only the
    // pixels mirror. With the sign in the offset the whole box swung to the
    // other side of the origin, so a mirrored `TopCentre` bar at y=480 drew
    // inside the frame in the editor while osu! left it hanging off the bottom.
    const float2 anchorOffset = (float2(0.5, 0.5) - sprite.anchor) * 2.0 * abs(sprite.halfSize);
    local += anchorOffset;

    // Rotate clockwise on screen. In this Y-down space that is the standard
    // rotation matrix; osu! measures sprite rotation the same way.
    const float c = cos(sprite.rotation);
    const float s = sin(sprite.rotation);
    const float2 rotated = float2(
        local.x * c - local.y * s,
        local.x * s + local.y * c);

    const float4 world = float4(rotated + sprite.position, 0.0, 1.0);

    // Map the unit UV onto this sprite's rectangle inside the atlas page, so
    // only its own pixels are sampled rather than the whole page.
    const float2 unitUV = kQuadUVs[corner];
    const float2 uvMin = sprite.uvRect.xy;
    const float2 uvMax = sprite.uvRect.zw;

    RasterizerData out;
    out.position = uniforms.projection * world;
    out.texCoord = mix(uvMin, uvMax, unitUV);
    out.color = sprite.color;
    out.textureIndex = sprite.textureIndex;
    return out;
}

fragment float4 spriteFragment(
    RasterizerData in [[stage_in]],
    texture2d_array<float> atlas [[texture(0)]],
    sampler atlasSampler [[sampler(0)]])
{
    const float4 texel = atlas.sample(atlasSampler, in.texCoord, in.textureIndex);

    // Atlas pixels arrive already premultiplied from Core Graphics, so the
    // tint scales the stored colour directly. Multiplying rgb by alpha again
    // here would darken every partly transparent edge.
    return float4(texel.rgb * in.color.rgb * in.color.a, texel.a * in.color.a);
}

"""#
}
