//
//  Shaders.metal
//  VrrDemo
//
//  Created by 吳文元 on 2026/12/17.
//

// File for Metal kernel and shader functions

#include <metal_stdlib>
#include <simd/simd.h>

// Including header shared between this Metal shader code and Swift/C code executing Metal API commands
#import "ShaderTypes.h"

using namespace metal;

typedef struct
{
    float3 position [[attribute(VertexAttributePosition)]];
    float2 texCoord [[attribute(VertexAttributeTexcoord)]];
    float3 normal   [[attribute(VertexAttributeNormal)]];
} Vertex;

typedef struct
{
    float4 position [[position]];
    float2 texCoord;
    float3 worldNormal;
    float3 worldPosition;
    float4 color;
} ColorInOut;

vertex ColorInOut vertexShader(Vertex in [[stage_in]],
                               uint instanceID [[instance_id]],
                               constant Uniforms & uniforms [[ buffer(BufferIndexUniforms) ]],
                               constant InstanceData * instances [[ buffer(BufferIndexInstances) ]])
{
    ColorInOut out;

    constant InstanceData & instance = instances[instanceID];
    float4 worldPosition = instance.modelMatrix * float4(in.position, 1.0);

    out.position = uniforms.projectionMatrix * uniforms.viewMatrix * worldPosition;
    out.worldPosition = worldPosition.xyz;
    // Instances only use uniform scale + rotation + translation, so the upper 3x3 is fine for normals.
    float3x3 normalMatrix = float3x3(instance.modelMatrix[0].xyz,
                                     instance.modelMatrix[1].xyz,
                                     instance.modelMatrix[2].xyz);
    out.worldNormal = normalize(normalMatrix * in.normal);
    out.texCoord = in.texCoord;
    out.color = instance.color;

    return out;
}

fragment float4 fragmentShader(ColorInOut in [[stage_in]],
                               constant Uniforms & uniforms [[ buffer(BufferIndexUniforms) ]],
                               texture2d<half> colorMap     [[ texture(TextureIndexColor) ]])
{
    constexpr sampler colorSampler(mip_filter::linear,
                                   mag_filter::linear,
                                   min_filter::linear,
                                   address::repeat);

    float3 albedo = float3(colorMap.sample(colorSampler, in.texCoord.xy).rgb) * in.color.rgb;

    float3 n = normalize(in.worldNormal);
    float3 l = normalize(uniforms.lightDirection.xyz);
    float3 v = normalize(uniforms.cameraPosition.xyz - in.worldPosition);
    float3 h = normalize(l + v);

    float diffuse  = max(dot(n, l), 0.0);
    float specular = pow(max(dot(n, h), 0.0), 32.0) * 0.35;
    float ambient  = 0.18;

    float3 lit = albedo * (ambient + diffuse) + specular;

    // Simple distance fog so the field fades out nicely.
    float dist = length(uniforms.cameraPosition.xyz - in.worldPosition);
    float fog = saturate((dist - 30.0) / 70.0);
    float3 fogColor = float3(0.05, 0.06, 0.09);

    float3 color = mix(lit, fogColor, fog);
    if (uniforms.outputParams.x > 0.5) {
        // Render target is not an _srgb format: apply the sRGB transfer function manually.
        color = select(1.055 * pow(color, 1.0 / 2.4) - 0.055, color * 12.92, color <= 0.0031308);
    }
    return float4(color, 1.0);
}

// MARK: - Status overlay
// Drawn into the same drawable as the scene, so full screen keeps a single layer
// (an updating overlay layer above a direct-to-display CAMetalLayer hangs the display driver).

typedef struct
{
    float4 position [[position]];
    float2 texCoord;
} OverlayInOut;

vertex OverlayInOut overlayVertex(uint vertexID [[vertex_id]],
                                  constant Uniforms & uniforms [[ buffer(BufferIndexUniforms) ]])
{
    // Triangle strip: (0,0) (1,0) (0,1) (1,1) in texture space; v = 0 is the top row.
    float2 uv = float2(vertexID & 1, vertexID >> 1);
    float4 rect = uniforms.overlayRect;
    OverlayInOut out;
    out.position = float4(mix(rect.x, rect.z, uv.x), mix(rect.y, rect.w, uv.y), 0.0, 1.0);
    out.texCoord = uv;
    return out;
}

fragment float4 overlayFragment(OverlayInOut in [[stage_in]],
                                texture2d<half> overlay [[ texture(TextureIndexColor) ]])
{
    constexpr sampler pixelSampler(mag_filter::nearest, min_filter::nearest);
    // Premultiplied alpha, blended with (one, oneMinusSourceAlpha).
    return float4(overlay.sample(pixelSampler, in.texCoord));
}
