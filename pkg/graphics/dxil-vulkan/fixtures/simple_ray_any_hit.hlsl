struct Payload { uint value; };
struct Attributes { float2 barycentrics; };
[shader("anyhit")]
void main(inout Payload payload, in Attributes attributes) { if (attributes.barycentrics.x < 0.0) IgnoreHit(); }
