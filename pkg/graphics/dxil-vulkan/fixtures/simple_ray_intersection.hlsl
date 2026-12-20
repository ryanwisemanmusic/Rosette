struct HitAttributes { float2 barycentrics; };
[shader("intersection")]
void main() {
    HitAttributes attributes = { float2(0.0, 0.0) };
    ReportHit(0.0, 0, attributes);
}
