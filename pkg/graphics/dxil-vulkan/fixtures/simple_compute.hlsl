RWStructuredBuffer<uint> Output : register(u0);

[numthreads(8, 4, 1)]
void main(uint3 dispatch_id : SV_DispatchThreadID) {
    Output[dispatch_id.x] = dispatch_id.y + dispatch_id.z;
}
