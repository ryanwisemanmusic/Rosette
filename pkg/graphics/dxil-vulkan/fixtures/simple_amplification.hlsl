struct Payload { uint value; };
groupshared Payload child_payload;
[numthreads(1, 1, 1)]
void main(uint group_index : SV_GroupIndex) {
    child_payload.value = group_index;
    GroupMemoryBarrierWithGroupSync();
    DispatchMesh(1, 1, 1, child_payload);
}
