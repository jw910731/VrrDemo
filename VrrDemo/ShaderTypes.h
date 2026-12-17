//
//  ShaderTypes.h
//  VrrDemo
//
//  Created by 吳文元 on 2026/12/17.
//

//
//  Header containing types and enum constants shared between Metal shaders and Swift/ObjC source
//
#ifndef ShaderTypes_h
#define ShaderTypes_h

#ifdef __METAL_VERSION__
#define NS_ENUM(_type, _name) enum _name : _type _name; enum _name : _type
typedef metal::int32_t EnumBackingType;
#else
#import <Foundation/Foundation.h>
typedef NSInteger EnumBackingType;
#endif

#include <simd/simd.h>

typedef NS_ENUM(EnumBackingType, BufferIndex)
{
    BufferIndexMeshPositions = 0,
    BufferIndexMeshGenerics  = 1,
    BufferIndexUniforms      = 2,
    BufferIndexInstances     = 3
};

typedef NS_ENUM(EnumBackingType, VertexAttribute)
{
    VertexAttributePosition  = 0,
    VertexAttributeTexcoord  = 1,
    VertexAttributeNormal    = 2,
};

typedef NS_ENUM(EnumBackingType, TextureIndex)
{
    TextureIndexColor    = 0,
};

/// Per-frame values shared by every draw.
typedef struct
{
    matrix_float4x4 projectionMatrix;
    matrix_float4x4 viewMatrix;
    vector_float4   lightDirection;   // xyz = direction towards the light (world space)
    vector_float4   cameraPosition;   // xyz = camera position (world space)
    vector_float4   outputParams;     // x = 1 to gamma-encode in the shader (non-sRGB render target)
    vector_float4   overlayRect;      // status overlay quad in NDC: (left, top, right, bottom)
} Uniforms;

/// Per-instance values for the instanced cube field.
typedef struct
{
    matrix_float4x4 modelMatrix;
    vector_float4   color;
} InstanceData;

#endif /* ShaderTypes_h */

