struct Payload { uint value; };
[shader("miss")]
void main(inout Payload payload) { payload.value = 0; }
