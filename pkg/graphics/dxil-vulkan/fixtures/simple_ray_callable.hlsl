struct CallData { uint value; };
[shader("callable")]
void main(inout CallData data) { data.value += 1; }
