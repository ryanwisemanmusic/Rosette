struct Payload { uint value; };
struct Attributes { float2 barycentrics; };
[shader("closesthit")]
void main(inout Payload payload, in Attributes attributes) { payload.value += (uint)attributes.barycentrics.x; }
