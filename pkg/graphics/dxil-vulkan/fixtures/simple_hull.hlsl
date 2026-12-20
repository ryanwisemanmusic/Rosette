struct ControlPoint { float3 position : POSITION; };
struct PatchFactors { float edge[3] : SV_TessFactor; float inside : SV_InsideTessFactor; };
PatchFactors patch_constants(InputPatch<ControlPoint, 3> points, uint primitive_id : SV_PrimitiveID) {
    PatchFactors result;
    result.edge[0] = 1.0; result.edge[1] = 1.0; result.edge[2] = 1.0; result.inside = 1.0;
    return result;
}
[domain("tri")]
[partitioning("integer")]
[outputtopology("triangle_cw")]
[outputcontrolpoints(3)]
[patchconstantfunc("patch_constants")]
ControlPoint main(InputPatch<ControlPoint, 3> points, uint control_point_id : SV_OutputControlPointID) {
    return points[control_point_id];
}
