#version 450
layout(location = 0) out vec4 outColor;
layout(push_constant) uniform PC { float seed; } pc;
void main() {
    float v = gl_FragCoord.x * 0.0007 + gl_FragCoord.y * 0.0013 + pc.seed;
    for (int i = 0; i < 64; ++i) v = fma(v, 1.000001, 0.0001);
    outColor = vec4(fract(v), fract(v * 1.3), fract(v * 1.7), 1.0);
}
