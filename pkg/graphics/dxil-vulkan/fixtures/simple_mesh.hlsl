struct Vertex { float4 position : SV_Position; };
[numthreads(1, 1, 1)]
[outputtopology("triangle")]
void main(out vertices Vertex vertices[3], out indices uint3 triangles[1]) {
    SetMeshOutputCounts(3, 1);
    vertices[0].position = float4(-1.0, -1.0, 0.0, 1.0);
    vertices[1].position = float4(3.0, -1.0, 0.0, 1.0);
    vertices[2].position = float4(-1.0, 3.0, 0.0, 1.0);
    triangles[0] = uint3(0, 1, 2);
}
