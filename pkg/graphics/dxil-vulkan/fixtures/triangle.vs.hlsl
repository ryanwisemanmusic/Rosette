struct VertexOutput {
    float4 position : SV_Position;
    float3 color : COLOR0;
};

VertexOutput vs_main(uint vertex_id : SV_VertexID) {
    VertexOutput output;
    if (vertex_id == 0) {
        output.position = float4(-1.0, -1.0, 0.0, 1.0);
        output.color = float3(1.0, 0.0, 0.0);
    } else if (vertex_id == 1) {
        output.position = float4(3.0, -1.0, 0.0, 1.0);
        output.color = float3(0.0, 1.0, 0.0);
    } else {
        output.position = float4(-1.0, 3.0, 0.0, 1.0);
        output.color = float3(0.0, 0.0, 1.0);
    }
    return output;
}
