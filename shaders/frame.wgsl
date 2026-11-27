// The frame's uniforms, as every shader reads them, put before each
// (`Reef/Render.lean`): as `Reef.frameBytes` encodes them, 480 bytes.

// Everything is drawn relative to the camera, which is at the origin of
// `viewProj`; `camera` is where it is in the world, for what is a function
// of the world's coordinates.
struct Frame {
  viewProj : mat4x4f,
  camera   : vec4f,  // where the camera is in the world; the angle a pixel subtends, in radians
  grid     : vec4f,  // spacing, major, extent, fade
  floor    : vec4f,  // a patch's cells a side, the leaves' range, the morph fraction, the height's amplitude
  eye      : vec4f,  // the camera's place in its leaf cell (x, z), the cell's size; w unused
  ripple   : vec4f,  // the waves' direction (x, z), the ripples' wavelength, their height, in metres
  tiling   : vec4f,  // the ripples' tile, in metres; the distance their displacement fades from, and to; the cavity's strength
  grain    : vec4f,  // the grains' tile, in metres; their relief; their speckle; w unused
  sun      : vec4f,  // where the sun's light comes from: unit; w unused
  right    : vec4f,  // the camera's right, and the tangent of half the view's width
  up       : vec4f,  // the camera's up, and the tangent of half the view's height
  forward  : vec4f,  // the camera's forward; w unused
  screen   : vec4f,  // the target's width and height, in pixels; the time, in seconds; w unused
  water    : vec4f,  // the surface's height above the floor's zero, in metres; the caustics' strength; z, w unused
  extinct  : vec4f,  // how fast the water takes each colour, per metre; w unused
  horizon  : vec4f,  // the water's colour seen level, far off
  zenith   : vec4f,  // ... seen up, toward the surface
  deep     : vec4f,  // ... seen down, into the depths
  sunlight : vec4f,  // the sun's light at the floor
  skylight : vec4f,  // the sky's, from all above
  caustic  : vec4f,  // the caustics' loop: its tile, in metres; its length, in seconds; its moments, the layers; the wind over the sea, 0 calm to 1 fresh, for the capillaries
  surface  : vec4f,  // the surface's grid, cells a side, and its reach from the camera, in metres; the nearest and farthest the camera sees
  shaft    : vec4f,  // the light in the water: its strength; the steps a pixel marches; how far, in metres; and the frame's exposure (shaders/resolve.wgsl)
  swell    : vec4f,  // the swell: its height, trough to crest, in metres; its period, in seconds; how far its waves' headings spread about the ripples', in radians; w unused
  swellK   : vec4f,  // the swell's four waves' wave numbers, radians a metre, by the dispersion relation at the water's depth (Reef.waveNumber)
  reef     : vec4f,  // the reef's field's box: its corner (xyz), a cell's width (Reef.reefOrigin, reefCell)
  reefDims : vec4f,  // its grid's points along x, y, z; w: 1 to show the bommies' envelope meshes alone
}

@group(0) @binding(0) var<uniform> frame : Frame;

// The ripples' tile (`shaders/ripples.wgsl`) and the grains'
// (`shaders/grains.wgsl`), with their mip levels, and how they are
// sampled: repeating, filtered by the pixel's footprint.
@group(0) @binding(2) var ripples : texture_2d<f32>;
@group(0) @binding(3) var rippleSampler : sampler;
@group(0) @binding(4) var grains : texture_2d_array<f32>;
@group(0) @binding(5) var horizons : texture_2d<f32>;
// The caustics, baked as a loop (`Reef/Caustics.lean`): a layer a moment,
// over one tile of the surface, the light over its brightest.
@group(0) @binding(6) var caustics : texture_2d_array<f32>;
const causticBrightest = 8.0;
// The sea's surface at this moment (`shaders/ocean.wgsl`, evolved each
// frame): the height and the slopes at each point of a grid over one
// tile, `seaPoints` a side.
@group(0) @binding(7) var<storage, read> sea : array<vec4f>;
// The reef's framework, the bommies' signed distance field
// (`shaders/reefbake.wgsl`): negative in the rock.
@group(0) @binding(8) var reefField : texture_3d<f32>;
// The seabed's map over the framework's box, baked once
// (shaders/seabed.wgsl): the sky and the sun the framework leaves the
// sand.
@group(0) @binding(9) var seabed : texture_2d<f32>;
// And the surge's flow about the framework (shaders/seabed.wgsl): how
// far its potential and its streamlines are moved from the open floor's,
// and how its potential's slope is changed.
@group(0) @binding(10) var seabedFlow : texture_2d<f32>;
const seaPoints = 256u;

// The swell at `xz`, in the world, at time `t`: what is left of the
// ocean's long waves over the reef's crest, a slow heave of the surface
// that the chop rides on. Three waves of periods that share no multiple,
// headed a little apart about the waves' direction (the ripples'), each
// swelling and fading over a minute or so out of step with the others,
// so that sets come and go and nothing repeats; at the speed shallow
// water gives a long wave, the square root of gravity times the depth.
// The height, and the slope along x and z. (Not in the caustics: at this
// depth a wave so long focuses nothing.)
const tau = 6.283185307;
const gravity = 9.81;

// Wave `i` of the swell: its period as a fraction of the swell's, its
// share of the height, its heading as a fraction of the spread, its
// phase, and how long its set is, in seconds. (Not arrays: indexing a
// constant array at run time came out as nothing on Metal.)
fn swellParams(i : i32) -> vec4f {
  if (i == 0) { return vec4f(1.0, 0.45, 0.0, 0.0); }
  if (i == 1) { return vec4f(1.21, 0.25, 1.0, 2.1); }
  if (i == 2) { return vec4f(0.83, 0.15, -0.7, 4.4); }
  // A second sea crossing the first, from a wind elsewhere: longer,
  // lower, half a right angle and more off; where the two cross, the
  // surface's crests and troughs knot into diamonds.
  return vec4f(1.55, 0.2, 3.6, 1.3);
}
fn swellSet(i : i32) -> f32 {
  if (i == 0) { return 73.0; }
  if (i == 1) { return 101.0; }
  if (i == 2) { return 59.0; }
  return 89.0;
}

// Which way wave `i` heads: about the waves' direction (the ripples').
fn swellHeading(i : i32) -> vec2f {
  let dir = frame.ripple.xy;
  let angle = frame.swell.z * swellParams(i).z;
  return vec2f(dir.x * cos(angle) - dir.y * sin(angle),
               dir.x * sin(angle) + dir.y * cos(angle));
}

// Wave `i` at `xz` and `t`: its amplitude, its wave number, its phase.
fn swellWave(i : i32, xz : vec2f, t : f32) -> vec4f {
  let p = swellParams(i);
  let period = frame.swell.y * p.x;
  let omega = tau / period;
  // (Not frame.swellK[i]: indexing a vector at run time came out as
  // nothing on Metal, as indexing a constant array did.)
  var k = frame.swellK.x;
  if (i == 1) { k = frame.swellK.y; }
  if (i == 2) { k = frame.swellK.z; }
  if (i == 3) { k = frame.swellK.w; }
  // The set: the wave's amplitude swelling and fading, slowly.
  let swelling = 0.7 + 0.3 * sin(t * tau / swellSet(i) + p.w * 1.7);
  let amplitude = frame.swell.x * 0.5 * p.y * swelling;
  let phase = k * dot(swellHeading(i), xz) - omega * t + p.w;
  return vec4f(amplitude, k, phase, 0.0);
}

// The swell at `xz` (the water's resting place) and `t`, as Gerstner
// has it: the water goes round in orbits, up and down and to and fro,
// so the surface's points move sideways too, which crowds the crests
// into narrow ridges and spreads the troughs flat. The height; the
// sideways reach, in metres (the orbit's, the amplitude over the
// hyperbolic tangent of the wave number times the depth); the slope of
// the surface, along x and z; and the curvature across the crests,
// positive under a crest, which focuses the sun's light a little.
struct Swell {
  height    : f32,
  offset    : vec2f,
  slope     : vec2f,
  curvature : f32,
}

fn swellAt(xz : vec2f, t : f32) -> Swell {
  var s : Swell;
  s.height = 0.0;
  s.offset = vec2f(0.0);
  s.slope = vec2f(0.0);
  s.curvature = 0.0;
  let depth = frame.water.x;
  // The trochoid's slope: the height's rate against the surface's
  // sideways motion, summed over the waves as a product would be.
  var sideways = 1.0;
  for (var i = 0; i < 4; i++) {
    let w = swellWave(i, xz, t);
    let heading = swellHeading(i);
    let reach = w.x / tanh(w.y * depth);
    s.height += w.x * sin(w.z);
    s.offset += reach * cos(w.z) * heading;
    s.slope += w.x * w.y * cos(w.z) * heading;
    s.curvature += w.x * w.y * w.y * sin(w.z);
    sideways -= reach * w.y * sin(w.z);
  }
  s.slope = s.slope / max(sideways, 0.3);
  return s;
}

// The surge: the water's sway along the floor under the swell at `xz`,
// at time `t`, in metres a second, for what lives there to follow: a
// wave's orbit, flattened at the bottom to a back-and-forth, its speed
// the amplitude times the frequency over the hyperbolic sine of the
// wave number times the depth.
fn surgeAt(xz : vec2f, t : f32) -> vec2f {
  var surge = vec2f(0.0);
  let depth = frame.water.x;
  for (var i = 0; i < 4; i++) {
    let w = swellWave(i, xz, t);
    let omega = tau / (frame.swell.y * swellParams(i).x);
    surge += w.x * omega / sinh(w.y * depth) * sin(w.z) * swellHeading(i);
  }
  return surge;
}

// How far the swell has carried the surface's water sideways at `xz`,
// at time `t`, in metres: the orbit's reach at the surface, the
// amplitude over the hyperbolic tangent of the wave number times the
// depth. The chop rides on the water, so its caustics slide back and
// forth on the floor with each wave.
fn swellDriftAt(xz : vec2f, t : f32) -> vec2f {
  return swellAt(xz, t).offset;
}

// The swell's bending of the sun's light that comes through at `xz`,
// at `t`, as it lands `fall` metres below: how far the landing is moved
// (the surface's tilt bends the ray by its share, a quarter, of the
// tilt), and how much brighter the light lands (the surface's curvature
// draws the rays together, under a crest, or apart, in a trough: a few
// percent at the floor's depth).
fn swellBending(xz : vec2f, t : f32, fall : f32) -> vec3f {
  return swellBendingOf(swellAt(xz, t), fall);
}

// The same, of the swell `s` already found there (`swellAt`: its four
// waves' sines and cosines are the dearest of the light's sums; a pixel
// wants them once).
fn swellBendingOf(s : Swell, fall : f32) -> vec3f {
  let bend = 1.0 - 1.0 / 1.333;
  let shift = s.slope * bend * fall;
  let focus = 1.0 / max(1.0 - s.curvature * bend * fall, 0.5);
  return vec3f(shift, focus);
}

// The sea's surface at `xz`, in the world, between the grid's points,
// at this moment: its height, and its slope along x and z; the swell
// under it.
fn seaAt(xz : vec2f) -> vec3f {
  let s = swellAt(xz, frame.screen.z);
  return chopAt(xz) + vec3f(s.height, s.slope);
}

// The chop alone at `xz` (the FFT sea, without the swell under it): for
// whoever has the swell there already.
fn chopAt(xz : vec2f) -> vec3f {
  let uv = xz / frame.caustic.x * f32(seaPoints);
  let i = vec2i(floor(uv));
  let f = fract(uv);
  let n = i32(seaPoints);
  let i00 = vec2u(vec2i((i.x % n + n) % n, (i.y % n + n) % n));
  let i11 = (i00 + vec2u(1u)) % seaPoints;
  let f00 = sea[i00.y * seaPoints + i00.x].xyz;
  let f10 = sea[i00.y * seaPoints + i11.x].xyz;
  let f01 = sea[i11.y * seaPoints + i00.x].xyz;
  let f11 = sea[i11.y * seaPoints + i11.x].xyz;
  return mix(mix(f00, f10, f.x), mix(f01, f11, f.x), f.y);
}

// The water, looking along `dir` (unit) into it with nothing in the
// way: the horizon's colour level, brighter up toward the surface,
// darker down.
fn water(dir : vec3f) -> vec3f {
  let up = smoothstep(-0.05, 0.6, dir.y);
  let down = smoothstep(0.05, -0.5, dir.y);
  return mix(mix(frame.horizon.rgb, frame.zenith.rgb, up), frame.deep.rgb, down);
}

// `colour`, seen through the water at `relative` from the camera: what
// the water has not taken of it, and the water's own light scattered in
// along the way, each colour at its own rate.
fn fogged(colour : vec3f, relative : vec3f) -> vec3f {
  let dist = length(relative);
  let through = exp(-frame.extinct.rgb * dist);
  return mix(water(relative / max(dist, 1e-4)), colour, through);
}

// How much of something `dist` from the camera shows, the rest fog: for
// what fades by an alpha (the overlays).
fn visible(dist : f32) -> f32 {
  return exp(-dist / frame.grid.w);
}

// Where `relative`, a point relative to the camera, is in the world.
fn toWorld(relative : vec3f) -> vec3f {
  return relative + frame.camera.xyz;
}

// A gradient at the lattice point `p`, by a hash of its integer
// coordinates (an integer hash, not a sine's, which fails far from the
// origin): a direction, not unit.
fn gradient(p : vec2i) -> vec2f {
  var h = (u32(p.x) * 0x8da6b343u) ^ (u32(p.y) * 0xd8163841u);
  h = h ^ (h >> 15u);
  h = h * 0x2c1b3c6du;
  h = h ^ (h >> 12u);
  let a = f32(h & 0xffffu) / 65535.0;
  let b = f32((h >> 16u) & 0xffffu) / 65535.0;
  return vec2f(a, b) * 2.0 - 1.0;
}

// Gradient noise at `p`: smooth, about -1 to 1, a feature a unit wide.
fn noise(p : vec2f) -> f32 {
  let i = vec2i(floor(p));
  let f = fract(p);
  let u = f * f * (3.0 - 2.0 * f);
  let a = dot(gradient(i), f);
  let b = dot(gradient(i + vec2i(1, 0)), f - vec2f(1.0, 0.0));
  let c = dot(gradient(i + vec2i(0, 1)), f - vec2f(0.0, 1.0));
  let d = dot(gradient(i + vec2i(1, 1)), f - vec2f(1.0, 1.0));
  return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

// The floor's height at `xz`, in the world: the large-scale elevation,
// four octaves of noise, from fifty metres across to two and a half, the
// mounds and hollows of a back-reef's sand, a metre and a half of relief
// in all at an amplitude of 1; and on that the sand waves and hummocks,
// a couple of metres across and under one, some centimetres high, the
// waves drawn out along the ripples' crests (across the waves'
// direction), as sand waves lie (`Reef.Floor.relief` bounds the whole).
// The ripples are on top of this (`shaders/sand.wgsl`); and what the
// reef's framework has made of the sand about it, its moats and its
// tails (`height`).
fn baseHeight(xz : vec2f) -> f32 {
  let dir = frame.ripple.xy;
  let along = vec2f(dot(xz, dir), dot(xz, vec2f(-dir.y, dir.x)));
  return frame.floor.w * (0.6 * noise(xz / 40.0) + 0.45 * noise(xz / 13.0 + 7.0)
                          + 0.25 * noise(xz / 5.0 + 3.0)
                          + 0.12 * noise(xz / 2.5 + 11.0))
       + 0.1 * noise(along / vec2f(1.6, 3.2) + 5.0)
       + 0.025 * noise(xz / 0.7 + 9.0);
}

// The floor's slope at `xz`, in the world (the height's rise along x and
// along z), from the height a step `e` either side.
fn floorSlope(xz : vec2f, e : f32) -> vec2f {
  let dx = height(xz + vec2f(e, 0.0)) - height(xz - vec2f(e, 0.0));
  let dz = height(xz + vec2f(0.0, e)) - height(xz - vec2f(0.0, e));
  return vec2f(dx, dz) / (2.0 * e);
}

// The sun as it is in the air, where the light comes from (up): Snell's
// law bends the water's direction (`frame.sun`) further from the
// vertical.
fn sunInSky() -> vec3f {
  let horizontal = frame.sun.xz;
  let sinWater = length(horizontal);
  let sinAir = min(1.333 * sinWater, 0.9995);
  let along = horizontal / max(sinWater, 1e-5);
  return vec3f(along.x * sinAir, sqrt(1.0 - sinAir * sinAir), along.y * sinAir);
}

// The clouds over the reef, at `xz` on their layer a kilometre up, at
// `t`: 0 clear sky to 1 thick cloud. Fair-weather cumulus, a few hundred
// metres across, a third of the sky, drifting with the wind.
const cloudHeight = 1000.0;
fn cloudsAt(xz : vec2f, t : f32) -> f32 {
  let p = (xz - frame.ripple.xy * t * 6.0) / 350.0;
  let n = 0.6 * noise(p) + 0.3 * noise(p * 2.3 + 5.0) + 0.1 * noise(p * 5.1 + 9.0);
  return smoothstep(0.08, 0.38, n);
}

// How much of the sun's light the clouds let through to `world`, under
// the water: where the sun's ray through it met the cloud layer. Shadows
// a few hundred metres across pass over the reef, softly.
fn cloudShade(world : vec3f, t : f32) -> f32 {
  let up = sunInSky();
  let layer = world.xz + up.xz / max(up.y, 0.1) * cloudHeight;
  return 1.0 - 0.65 * cloudsAt(layer, t);
}

// What floats on the surface at `xz` (where the surface is), at `t`,
// within an edge `edge` metres soft: how much of it there is, 0 to 1,
// and which: 0 a leaf, 1 a blade of seagrass, 2 a clump of sargassum,
// 3 flecks. Things a lagoon by a vegetated cay carries: flecks of
// organic matter everywhere, seagrass blades and leaves a few to ten
// square metres; gathered by the wind's surface circulation (Langmuir's)
// into windrows, lines along the wind eight metres or so apart, dense in
// the lines and sparse between, wandering. One to some of the cells of a
// grid a metre and a half across, riding with the water (the swell's
// orbits, `offset`, and the wind's slow drift), each turned its own way
// and turning slowly; kept well inside its cell, so that a point need
// look in its own cell only.
fn debrisAt(xz : vec2f, offset : vec2f, t : f32, edge : f32) -> vec2f {
  let dir = frame.ripple.xy;
  let rest = xz - offset - dir * t * 0.12;
  let cell = 1.5;
  let base = vec2i(floor(rest / cell));
  // The windrows: across the wind, every eight metres or so, wandering.
  let across = dot(rest, vec2f(-dir.y, dir.x));
  let along = dot(rest, dir);
  let row = abs(fract((across + 2.0 * noise(vec2f(along / 20.0, 3.0))) / 8.0) - 0.5) * 2.0;
  let gathered = mix(0.12, 0.9, smoothstep(0.75, 0.95, row));
  var cover = 0.0;
  var kind = 0.0;
  for (var j = 0; j <= 0; j++) {
    for (var i = 0; i <= 0; i++) {
      let c = base + vec2i(i, j);
      var h = (u32(c.x) * 0x8da6b343u) ^ (u32(c.y) * 0xd8163841u) ^ 0x9e37u;
      h = h ^ (h >> 15u); h = h * 0x2c1b3c6du; h = h ^ (h >> 12u);
      let r0 = f32(h & 0xffu) / 255.0;
      let r1 = f32((h >> 8u) & 0xffu) / 255.0;
      let r2 = f32((h >> 16u) & 0xffu) / 255.0;
      let r3 = f32((h >> 24u) & 0xffu) / 255.0;
      // Flecks wherever; the larger things where the rows gather them.
      let chance = select(gathered * 0.5, 0.6, r3 < 0.35);
      if (r0 > chance) { continue; }
      let centre = (vec2f(c) + vec2f(r1, r2) * 0.64 + 0.18) * cell;
      let angle = r3 * 6.2832 + t * (r1 - 0.5) * 0.15;
      let along = vec2f(cos(angle), sin(angle));
      let d = rest - centre;
      let u = dot(d, along);
      let v = dot(d, vec2f(-along.y, along.x));
      // Flecks the most, then seagrass, leaves, and sargassum the least.
      let pick = fract(r0 * 7.31 + r3 * 3.7);
      var which = 3.0;
      if (r3 >= 0.35) {
        if (pick < 0.45) { which = 1.0; } else if (pick < 0.8) { which = 0.0; } else { which = 2.0; }
      }
      var sd = 1.0;  // signed distance, metres, inside negative
      if (which < 1.0) {
        // A leaf: an almond eight to fourteen centimetres long.
        let len = 0.04 + 0.03 * r2;
        let wid = len * 0.45 * (1.0 - (u / len) * (u / len));
        sd = max(abs(u) - len, abs(v) - max(wid, 0.0));
      } else if (which < 2.0) {
        // A blade of seagrass: a strip a centimetre wide, twenty to
        // forty long, gently curved.
        let len = 0.1 + 0.1 * r1;
        let bend = v - 0.6 * (u * u) / len * (r2 - 0.5);
        sd = max(abs(u) - len, abs(bend) - 0.005);
      } else if (which < 3.0) {
        // Sargassum: a clump of little bladders and fronds.
        sd = 1.0;
        for (var k = 0u; k < 7u; k++) {
          let a = f32(k) * 2.39996 + r3 * 6.0;
          let rad = (0.03 + 0.08 * fract(f32(k) * 0.618 + r1)) * (0.8 + 0.4 * r2);
          let at = vec2f(cos(a), sin(a)) * rad;
          sd = min(sd, length(vec2f(u, v) - at) - (0.012 + 0.012 * fract(f32(k) * 0.37 + r2)));
        }
      } else {
        // Flecks: a few specks, a few millimetres each.
        sd = 1.0;
        for (var k = 0u; k < 5u; k++) {
          let a = f32(k) * 2.39996 + r2 * 6.0;
          let at = vec2f(cos(a), sin(a)) * (0.05 + 0.15 * fract(f32(k) * 0.71 + r3));
          sd = min(sd, length(vec2f(u, v) - at) - 0.004);
        }
      }
      let here = 1.0 - smoothstep(-edge, edge, sd);
      if (here > cover) { cover = here; kind = which; }
    }
  }
  return vec2f(cover, kind);
}

// The reef's framework's distance at `p`, in metres, negative in the rock:
// between the field's points (`blended`), or the nearest's; far, outside
// its box.
fn reefDistance(p : vec3f, blended : bool) -> f32 {
  let g = (p - frame.reef.xyz) / frame.reef.w;
  let top = frame.reefDims.xyz - 1.0;
  if (any(g < vec3f(0.0)) || any(g > top)) { return 100.0; }
  if (!blended) { return textureLoad(reefField, vec3i(round(g)), 0).r; }
  let i = vec3i(floor(min(g, top - 0.001)));
  let f = g - vec3f(i);
  let a = mix(textureLoad(reefField, i, 0).r, textureLoad(reefField, i + vec3i(1, 0, 0), 0).r, f.x);
  let b = mix(textureLoad(reefField, i + vec3i(0, 1, 0), 0).r, textureLoad(reefField, i + vec3i(1, 1, 0), 0).r, f.x);
  let c = mix(textureLoad(reefField, i + vec3i(0, 0, 1), 0).r, textureLoad(reefField, i + vec3i(1, 0, 1), 0).r, f.x);
  let d = mix(textureLoad(reefField, i + vec3i(0, 1, 1), 0).r, textureLoad(reefField, i + vec3i(1, 1, 1), 0).r, f.x);
  return mix(mix(a, b, f.y), mix(c, d, f.y), f.z);
}

// How the reef's framework shades `p` on the sand: the sky it hides
// (occlusion, 1 none), and the sun (its shadow, 1 none), marched through
// the field toward the sun, between the field's points (its nearest
// point's would draw the cells' steps on the sand). The penumbra widens
// with the distance to what casts it, as the sun's disc and the light
// scattered about it make it.
fn reefShade(p : vec3f) -> vec2f {
  let near = reefDistance(p, true);
  if (near > 6.0) { return vec2f(1.0); }
  let ao = mix(0.45, 1.0, smoothstep(0.0, 1.2, near));
  let sun = frame.sun.xyz;
  var t = max(near, 0.05);
  var lit = 1.0;
  // (A ray grazing up the rock's face finds it near all the way: its
  // steps grow with the distance, so that it reaches what overhangs it
  // within the steps it has, and does not end short, in the light.)
  for (var s = 0; s < 96; s++) {
    let h = reefDistance(p + sun * t, true);
    lit = min(lit, 0.5 + 0.5 * h / (0.06 * t + 0.02));
    t += clamp(h * 0.7, 0.02 + 0.03 * t, 0.4);
    if (lit < 0.0 || t > 7.0) { break; }
  }
  return vec2f(ao, smoothstep(0.0, 1.0, clamp(lit, 0.0, 1.0)));
}

// The seabed's map at `xz` (shaders/seabed.wgsl): the sky the framework
// leaves the sand there, and the sun; how much it has lowered or raised
// the sand, in metres; and how freely the sand moves there (1 as on the
// open floor). Outside its box, the open floor's.
fn seabedAt(xz : vec2f) -> vec4f {
  let extent = (frame.reefDims.xz - 1.0) * frame.reef.w;
  let uv = (xz - frame.reef.xz) / extent;
  if (any(uv < vec2f(0.0)) || any(uv > vec2f(1.0))) { return vec4f(1.0, 1.0, 0.0, 1.0); }
  return textureSampleLevel(seabed, rippleSampler, uv, 0.0);
}

// The floor's height at `xz`, in the world: the open floor's, and what
// the reef's framework has made of it.
fn height(xz : vec2f) -> f32 {
  return baseHeight(xz) + seabedAt(xz).z;
}

// The surge's flow about the framework at `xz` (shaders/seabed.wgsl):
// what its potential and its stream function gain there (in metres,
// along the surge and across it), and what its potential's gradient
// gains (in the world's x and z); nothing outside its box.
fn flowAt(xz : vec2f) -> vec4f {
  let extent = (frame.reefDims.xz - 1.0) * frame.reef.w;
  let uv = (xz - frame.reef.xz) / extent;
  if (any(uv < vec2f(0.0)) || any(uv > vec2f(1.0))) { return vec4f(0.0); }
  return textureSampleLevel(seabedFlow, rippleSampler, uv, 0.0);
}

// The grains' tile is small, and would show its repeating a few tile
// widths off; so it is read through a grid of triangles, each corner of
// which reads the tile from a place of its own, and the three readings
// blended by how near the corners are (Heitz and Neyret, "High-
// Performance By-Example Noise using a Histogram-Preserving Blending
// Operator", 2018): no two triangles show the same part of the tile,
// and no seam between them. The triangles are smaller than the tile, so
// that it never repeats even within one (a grid of a few tiles across
// let it, and the repeat showed at a metre). A blend of three is flatter
// than any one, so what varies is scaled back up by the weights' length:
// the tilt, which varies about zero, and the brightness, which varies
// about a half.
const grainTriangles = 0.4;  // tile widths across one

// Where `uv`, in tile widths, falls in the grid of triangles: the
// three corners, and how near each (the barycentric weights).
fn triangleAt(uv : vec2f) -> mat3x3f {
  let skewed = mat2x2f(1.0, 0.0, -0.57735027, 1.15470054) * (uv / grainTriangles);
  let base = floor(skewed);
  let f = fract(skewed);
  if (f.x + f.y < 1.0) {
    return mat3x3f(vec3f(base, 1.0 - f.x - f.y),
                   vec3f(base + vec2f(1.0, 0.0), f.x),
                   vec3f(base + vec2f(0.0, 1.0), f.y));
  }
  return mat3x3f(vec3f(base + vec2f(1.0, 1.0), f.x + f.y - 1.0),
                 vec3f(base + vec2f(1.0, 0.0), 1.0 - f.y),
                 vec3f(base + vec2f(0.0, 1.0), 1.0 - f.x));
}

// The place a corner `corner` of the grid reads the tile from: an
// offset of its own, in tile widths.
fn cornerOffset(corner : vec2f) -> vec2f {
  let c = vec2i(corner);
  var h = (u32(c.x) * 0x8da6b343u) ^ (u32(c.y) * 0xd8163841u) ^ 0x3u;
  h = h ^ (h >> 15u);
  h = h * 0x2c1b3c6du;
  h = h ^ (h >> 12u);
  return vec2f(f32(h & 0xffffu), f32((h >> 16u) & 0xffffu)) / 65535.0;
}

// The grains' tile at `xz`, in the world, read through the grid of
// triangles, for a pixel whose footprint is `along` and `across`, the
// grains `coarser` times their size (the sand sorted: coarser in the
// ripples' troughs, finer on their crests): the normal, not unit
// (shorter where the filtering has averaged it), and the brightness. The
// tilt and the brightness are scaled back up to the tile's contrast; the
// normal's height is the plain blend, as its length is what is wanted
// of it.
fn grainsAt(xz : vec2f, along : vec2f, across : vec2f, coarser : f32,
            still : f32) -> vec4f {
  let uv = xz / frame.grain.x;
  let corners = triangleAt(uv);
  var sum = vec4f(0.0);
  var weights = 0.0;
  for (var i = 0; i < 3; i++) {
    let corner = corners[i];
    // Scaled about the corner, not the world's origin: the scale varies
    // over the ripples, and about the origin that would smear the tile.
    let cornerUV = mat2x2f(1.0, 0.0, 0.5, 0.8660254) * corner.xy * grainTriangles;
    let local = (uv - cornerUV) / coarser + cornerUV;
    // The layer with the traces where the sand is still, the one without
    // where it moves: both, blended, where it is between.
    let at = local + cornerOffset(corner.xy);
    let dx = along / (frame.grain.x * coarser);
    let dy = across / (frame.grain.x * coarser);
    let read = mix(textureSampleGrad(grains, rippleSampler, at, 1, dx, dy),
                   textureSampleGrad(grains, rippleSampler, at, 0, dx, dy), still);
    sum += corner.z * (read - 0.5);
    weights += corner.z * corner.z;
  }
  let scaled = sum / sqrt(weights);
  return vec4f(scaled.x * 2.0, sum.y * 2.0, scaled.z * 2.0, scaled.w + 0.5);
}

// The sand's own colour where the seabed's map says `bed`
// (`seabedAt`), with a grain of brightness `bright` (the grains' tile's)
// and the ripples' crest `crest` (0 trough, 1 crest): the moat's coarse
// sand greyer and darker and more speckled, the tails' fine sand paler.
// The floor and the sand banked on the rock both colour it so, so that
// the two match where they meet.
fn sandColour(bed : vec4f, bright : f32, crest : f32) -> vec3f {
  let coarse = smoothstep(0.02, 0.12, -bed.z);
  let fine = smoothstep(0.01, 0.05, bed.z);
  let tint = mix(mix(vec3f(1.0), vec3f(0.86, 0.84, 0.8), coarse), vec3f(1.1, 1.08, 1.05), fine);
  return vec3f(0.66, 0.5, 0.26) * tint
    * mix(1.0, 2.0 * bright, frame.grain.z * (1.0 + 1.2 * coarse))
    * mix(0.88, 1.0, crest);
}

// How much coarser than the open floor's the grains are where the
// seabed's map says `bed`: coarse in the moat, fine in the tails.
fn sandSorting(bed : vec4f) -> f32 {
  return mix(1.0, 1.9, smoothstep(0.02, 0.12, -bed.z)) * mix(1.0, 0.8, smoothstep(0.01, 0.05, bed.z));
}

// Oren and Nayar's diffuse lighting of a rough surface, `sigma2` the
// square of its roughness (the spread of its facets, in radians), with
// normal `n`, lit from `l`, seen from `v`: like Lambert's, but a rough
// surface shows the same from every angle when lit from behind the
// viewer, and darkens toward the light, as sand does.
fn roughDiffuse(n : vec3f, l : vec3f, v : vec3f, sigma2 : f32) -> f32 {
  let nl = max(dot(n, l), 0.0);
  let nv = max(dot(n, v), 0.0);
  let a = 1.0 - 0.5 * sigma2 / (sigma2 + 0.33);
  let b = 0.45 * sigma2 / (sigma2 + 0.09);
  let s = dot(l, v) - nl * nv;
  let t = select(1.0, max(nl, nv), s > 0.0);
  return nl * (a + b * s / max(t, 1e-4));
}
