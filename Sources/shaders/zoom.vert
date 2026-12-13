#version 330 core
layout(location = 0) in vec2 position;
layout(location = 1) in vec2 texcoord_in;

uniform vec2 cameraPos;
uniform float cameraScale;
uniform vec2 windowSize;
uniform vec2 screenshotSize;
uniform bool mirrorImage;
uniform float mirrorPivotImageX;
out vec2 texcoord;

void main() {
    vec2 imagePosition = position * screenshotSize;
    if (mirrorImage) imagePosition.x = 2.0 * mirrorPivotImageX - imagePosition.x;
    vec2 screen = (imagePosition - cameraPos - screenshotSize * 0.5) * cameraScale + windowSize * 0.5;
    vec2 clip = vec2(screen.x / windowSize.x * 2.0 - 1.0,
                     1.0 - screen.y / windowSize.y * 2.0);
    gl_Position = vec4(clip, 0.0, 1.0);
    texcoord = texcoord_in;
}
