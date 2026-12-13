#version 330 core
in vec2 texcoord;
out vec4 fragmentColor;

uniform sampler2D screenTexture;
uniform vec2 cursorPos;
uniform float flashlightRadius;
uniform float shadowStrength;
uniform float cameraScale;
uniform float windowHeight;

void main() {
    vec2 cursorGL = vec2(cursorPos.x, windowHeight - cursorPos.y);
    float outside = step(flashlightRadius * cameraScale,
                         distance(gl_FragCoord.xy, cursorGL));
    vec4 source = texture(screenTexture, texcoord);
    fragmentColor = vec4(source.rgb * (1.0 - outside * shadowStrength), source.a);
}
