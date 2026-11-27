// The light in the water, drawn at a quarter of the target's size
// (`shaders/shafts.wgsl`), added over the scene at full size: each
// pixel the mean of the twenty-five small pixels about it, which smooths
// the march's grain away and softens the rays (`Reef/Render.lean`).
// The mean taken at the small size, along x then along y (`fs_x`,
// `fs_y`), and read once a pixel, between its texels, at the full: the
// same as twenty-five reads a pixel there, at a sixteenth of the reads.

@group(1) @binding(0) var shaftLight : texture_2d<f32>;
@group(1) @binding(1) var shaftSampler : sampler;

struct Out {
  @builtin(position) position : vec4f,
}

@vertex fn vs(@builtin(vertex_index) i : u32) -> Out {
  let xy = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  var out : Out;
  out.position = vec4f(xy * 2.0 - 1.0, 0.0, 1.0);
  return out;
}

// The mean of the five texels along `step` about `at`, held to the
// texture at its edges.
fn boxed(at : vec2i, step : vec2i) -> vec4f {
  let last = vec2i(textureDimensions(shaftLight)) - 1;
  var sum = vec3f(0.0);
  for (var k = -2; k <= 2; k++) {
    sum += textureLoad(shaftLight, clamp(at + step * k, vec2i(0), last), 0).rgb;
  }
  return vec4f(sum / 5.0, 1.0);
}

@fragment fn fs_x(in : Out) -> @location(0) vec4f {
  return boxed(vec2i(in.position.xy), vec2i(1, 0));
}

@fragment fn fs_y(in : Out) -> @location(0) vec4f {
  return boxed(vec2i(in.position.xy), vec2i(0, 1));
}

@fragment fn fs(in : Out) -> @location(0) vec4f {
  let uv = in.position.xy / frame.screen.xy;
  return vec4f(textureSampleLevel(shaftLight, shaftSampler, uv, 0.0).rgb, 1.0);
}
