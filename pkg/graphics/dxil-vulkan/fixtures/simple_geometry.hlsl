struct Vertex { float4 position : SV_Position; };
[maxvertexcount(3)]
void main(triangle Vertex input[3], inout TriangleStream<Vertex> output_stream) {
    output_stream.Append(input[0]);
    output_stream.Append(input[1]);
    output_stream.Append(input[2]);
    output_stream.RestartStrip();
}
