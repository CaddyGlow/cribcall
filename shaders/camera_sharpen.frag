#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform sampler2D uImage;
out vec4 fragColor;

float luma(vec2 uv) {
  return dot(texture(uImage, uv).rgb, vec3(0.2126, 0.7152, 0.0722));
}

void main() {
  vec2 uv = FlutterFragCoord().xy / uSize;
#if defined(IMPELLER_TARGET_OPENGLES) && !defined(IMPELLER_OPENGLES_UNFLIPPED_DEPRECATED)
  uv.y = 1.0 - uv.y;
#endif
  vec2 stepUV = 2.0 / uSize;
  vec4 center = texture(uImage, uv);
  float y = dot(center.rgb, vec3(0.2126, 0.7152, 0.0722));
  float n = luma(uv - vec2(0.0, stepUV.y));
  float s = luma(uv + vec2(0.0, stepUV.y));
  float w = luma(uv - vec2(stepUV.x, 0.0));
  float e = luma(uv + vec2(stepUV.x, 0.0));
  float lo = min(y, min(min(n, s), min(w, e)));
  float hi = max(y, max(max(n, s), max(w, e)));
  // Limit sharpening in flat areas and keep the result within local contrast.
  float detail = 0.65 * (y - 0.25 * (n + s + w + e));
  float gain = smoothstep(0.015, 0.075, hi - lo);
  float sharp = clamp(y + gain * clamp(detail, -0.04, 0.04), lo, hi);
  fragColor = vec4(clamp(center.rgb + (sharp - y), 0.0, center.a), center.a);
}
