struct ControlPoint { float3 position : POSITION; };
struct PatchFactors { float edge[3] : SV_TessFactor; float inside : SV_InsideTessFactor; };
[domain("tri")]
float4 main(PatchFactors factors, float3 location : SV_DomainLocation, const OutputPatch<ControlPoint, 3> points) : SV_Position {
    return float4(points[0].position * location.x + points[1].position * location.y + points[2].position * location.z, 1.0);
}
