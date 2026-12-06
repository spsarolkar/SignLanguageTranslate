#include <metal_stdlib>
using namespace metal;
struct AtlasVertex { float4 position; float4 color; };
struct AtlasRaster { float4 position [[position]]; float4 color; float size [[point_size]]; };
vertex AtlasRaster atlas_vertex(uint index [[vertex_id]],const device AtlasVertex *vertices [[buffer(0)]],constant float4x4 &matrix [[buffer(1)]]) {
    AtlasRaster output; AtlasVertex input=vertices[index];
    output.position=matrix*float4(input.position.xyz,1); output.color=input.color;output.size=input.position.w;
    return output;
}
fragment float4 atlas_point(AtlasRaster input [[stage_in]],float2 point [[point_coord]]) {
    if(distance(point,float2(0.5))>0.5) discard_fragment();
    return input.color;
}
fragment float4 atlas_line(AtlasRaster input [[stage_in]]) { return input.color; }
