// The bommies, drawn (`Reef/Bommies.lean`): the mesh baked at the start
// (shaders/reefbake.wgsl), its vertices read from a buffer. The material
// is old reef limestone: grey, crusted pink with coralline algae on the
// faces that see the light, furred olive-brown with algal turf, sand
// settled in its low places, darker in its hollows; close up, the coral
// it was, worn and bored and crusted (the detail tile,
// shaders/rockdetail.wgsl, read from three sides). Where it meets the
// sand, sand-blasted pale and bare a hand or two up, the sand banked into
// its pits, and the sand shading its foot. Lit as the sand is: the
// sky, as much as the rock lets in (the baked occlusion), and the sun
// through the caustics, the clouds and the swell, where the rock does not
// shade itself (the baked shadow); fogged by the water.

struct Vertex {
  position : vec3f,
  ao       : f32,
  normal   : vec3f,
  shadow   : f32,
}

@group(1) @binding(0) var<storage, read> vertices : array<Vertex>;
// The rock's detail tile, and its sampler (repeating, filtered).
@group(1) @binding(1) var rockDetail : texture_2d_array<f32>;
@group(1) @binding(2) var rockSampler : sampler;

// The reef's field, the rock's mass (shaders/rock.wgsl), read between
// its points: for the march in to the rock from the mass's mesh, which is
// inflated to hold all of the rock's detail.
@group(1) @binding(4) var massField : texture_3d<f32>;
// How far the mesh is inflated out of the mass (`Reef.reefIso`).
const reefShell = 0.09;
@group(1) @binding(7) var massSampler : sampler;
// The bands' noise (shaders/rock.wgsl).
@group(1) @binding(5) var bandsIn : texture_3d<f32>;
@group(1) @binding(6) var bandsSampler : sampler;

fn bandNoise(p : vec3f) -> vec4f {
  let uvw = (p * f32(bandTexels) + 0.5) / f32(bandPeriod * bandTexels);
  return textureSampleLevel(bandsIn, bandsSampler, uvw, 0.0);
}

// The rock's mass's distance at `p`, in the world.
fn massAt(p : vec3f) -> f32 {
  let uvw = ((p - frame.reef.xyz) / frame.reef.w + 0.5) / frame.reefDims.xyz;
  return textureSampleLevel(massField, massSampler, uvw, 0.0).r;
}

// The mass's normal at `p`: its field's gradient, by differences on a
// tetrahedron 6 cm across (more than half a cell, so smooth across them).
fn fieldNormal(p : vec3f) -> vec3f {
  let e = 0.06;
  let a = vec3f(1.0, -1.0, -1.0);
  let b = vec3f(-1.0, -1.0, 1.0);
  let c = vec3f(-1.0, 1.0, -1.0);
  let d = vec3f(1.0, 1.0, 1.0);
  return normalize(a * massAt(p + a * e) + b * massAt(p + b * e)
                   + c * massAt(p + c * e) + d * massAt(p + d * e));
}

// The detail tile's width, in metres (`Reef.rockTileWidth`).
const rockTile = 0.25;

struct Out {
  @builtin(position) position : vec4f,
  @location(0) relative : vec3f,
  @location(1) normal   : vec3f,
  @location(2) ao       : f32,
  @location(3) shadow   : f32,
}

// What the march finds at a pixel (`fs`), for its shading (`fsShade`),
// a pass of its own after: the rock's normal and the sky the vertices
// say it sees; the distance to it along the pixel's ray (its bits), and,
// as half floats, the finer bands' height there and the vertices'
// shadow, and the mass's normal (0 where there is no rock: the target
// cleared). (The mass's normal, with the bands the field holds, is the
// same from wherever it is seen: what the rock is made of, where sand
// settles and growth spreads, how much sky and sun reach it, go by it.
// The full normal, its finer bands fading in as the pixel's footprint
// shrinks, only lights it: by it, all of those would slide over the rock
// as the camera moved.) The march's
// pass alone small: so that the GPU holds many of its pixels in flight,
// hiding the waits on its reads behind each other.
struct Marched {
  @location(0) surface : vec4f,
  @location(1) found   : vec4u,
  // The rock's own depth, where the march found it, not the mesh's.
  @builtin(frag_depth) depth : f32,
}

@group(2) @binding(0) var marchedSurface : texture_2d<f32>;
@group(2) @binding(1) var marchedFound : texture_2d<u32>;

// A unit vector in two numbers, and back: octahedral.
fn octEncode(n : vec3f) -> vec2f {
  let p = n.xz / (abs(n.x) + abs(n.y) + abs(n.z));
  if (n.y >= 0.0) { return p; }
  return (1.0 - abs(p.yx)) * select(vec2f(-1.0), vec2f(1.0), p >= vec2f(0.0));
}

fn octDecode(e : vec2f) -> vec3f {
  var n = vec3f(e.x, 1.0 - abs(e.x) - abs(e.y), e.y);
  let t = max(-n.y, 0.0);
  n.x += select(t, -t, n.x >= 0.0);
  n.z += select(t, -t, n.z >= 0.0);
  return normalize(n);
}

@vertex fn vs(@builtin(vertex_index) i : u32) -> Out {
  let v = vertices[i];
  var out : Out;
  out.relative = v.position - frame.camera.xyz;
  out.position = frame.viewProj * vec4f(out.relative, 1.0);
  out.normal = v.normal;
  out.ao = v.ao;
  out.shadow = v.shadow;
  return out;
}

// Noise over a surface of normal `n` at `p`, by its three planes, each
// weighted by how square it faces them: about -1 to 1. A plane the
// surface hardly faces is not read at all (most faces need one or two).
fn triplanar(p : vec3f, w : vec3f) -> f32 {
  var sum = 0.0;
  if (w.x > 0.02) { sum += noise(p.yz) * w.x; }
  if (w.y > 0.02) { sum += noise(p.xz + 7.3) * w.y; }
  if (w.z > 0.02) { sum += noise(p.xy + 3.1) * w.z; }
  return 2.2 * sum;
}

// The frame's gradient noise (`noise`) at `p`, with its gradient there:
// value, d/dx, d/dy.
fn noiseGrad(p : vec2f) -> vec3f {
  let i = vec2i(floor(p));
  let f = fract(p);
  let u = f * f * (3.0 - 2.0 * f);
  let du = 6.0 * f * (1.0 - f);
  let ga = gradient(i);
  let gb = gradient(i + vec2i(1, 0));
  let gc = gradient(i + vec2i(0, 1));
  let gd = gradient(i + vec2i(1, 1));
  let va = dot(ga, f);
  let vb = dot(gb, f - vec2f(1.0, 0.0));
  let vc = dot(gc, f - vec2f(0.0, 1.0));
  let vd = dot(gd, f - vec2f(1.0, 1.0));
  let k = va - vb - vc + vd;
  let value = va + u.x * (vb - va) + u.y * (vc - va) + u.x * u.y * k;
  let d = ga + u.x * (gb - ga) + u.y * (gc - ga) + u.x * u.y * (ga - gb - gc + gd)
    + du * vec2f(vb - va + u.y * k, vc - va + u.x * k);
  return vec3f(value, d);
}

// `triplanar` with its gradient over the world, at `p` scaled `scale`
// from the world: value, and d/dx, d/dy, d/dz. Exact, so a bump made of it
// needs no differences between pixels (which, through the weights, would
// crease along every triangle's edge).
fn triplanarGrad(p : vec3f, scale : f32, w : vec3f) -> vec4f {
  var sum = vec4f(0.0);
  if (w.x > 0.02) { let g = noiseGrad(p.yz); sum += vec4f(g.x, 0.0, g.y, g.z) * w.x; }
  if (w.y > 0.02) { let g = noiseGrad(p.xz + 7.3); sum += vec4f(g.x, g.y, 0.0, g.z) * w.y; }
  if (w.z > 0.02) { let g = noiseGrad(p.xy + 3.1); sum += vec4f(g.x, g.y, g.z, 0.0) * w.z; }
  return 2.2 * vec4f(sum.x, sum.yzw * scale);
}

// How much of the sky the rock leaves `p` on it, normal `n`: the field
// sampled out along the normal, a hand to a metre (between its points,
// so smooth; too far out to see the rock's small pits, which the detail
// tile darkens itself). Per pixel, near: the vertices' own, baked at the
// rock's every pit and interpolated, would draw the mesh's cells.
fn rockOcclusion(p : vec3f, n : vec3f) -> f32 {
  var occluded = 0.0;
  var total = 0.0;
  for (var k = 1; k <= 4; k++) {
    let d = 0.12 * f32(k * k);
    let weight = 1.0 / f32(k);
    occluded += weight * clamp((d - massAt(p + n * d)) / d, 0.0, 1.0);
    total += weight;
  }
  return clamp(1.0 - 1.1 * occluded / total, 0.0, 1.0);
}

// The sun's light at `p` on the rock, its normal `n`, marched through the
// reef's field toward the sun (`reefDistance`): for where the shadow
// baked at the vertices changes, which between vertices a hand apart
// would draw its edge as their triangles'.
fn rockShadow(p : vec3f, n : vec3f) -> f32 {
  let sun = frame.sun.xyz;
  // (Started a cell out from the rock, along its normal: the field
  // between its points is not quite the mesh, and nearer it would find
  // the rock's own face and streak it with shadow.)
  var t = 0.06;
  var lit = 1.0;
  for (var s = 0; s < 24; s++) {
    let h = massAt(p + n * 0.1 + sun * t);
    lit = min(lit, 0.5 + 0.5 * h / (0.05 * t + 0.015));
    t += clamp(h * 0.8, 0.03 + 0.03 * t, 0.5);
    if (lit <= 0.0 || t > 8.0) { break; }
  }
  return smoothstep(0.0, 1.0, clamp(lit, 0.0, 1.0));
}

// The detail tile over the rock, read from its three planes as their
// weights `w` say, `layer` of it, at `scale` tiles a tile's width, with
// the pixel's footprint `fx`, `fy` (in tiles); each plane's own offset,
// so that no two planes' features line up.
struct Planes {
  x : vec4f,
  y : vec4f,
  z : vec4f,
}

fn detailPlanes(p : vec3f, fx : vec3f, fy : vec3f, w : vec3f, layer : i32) -> Planes {
  var r : Planes;
  if (w.x > 0.02) { r.x = textureSampleGrad(rockDetail, rockSampler, p.yz + vec2f(0.31, 0.17), layer, fx.yz, fy.yz); }
  if (w.y > 0.02) { r.y = textureSampleGrad(rockDetail, rockSampler, p.xz + vec2f(0.63, 0.41), layer, fx.xz, fy.xz); }
  if (w.z > 0.02) { r.z = textureSampleGrad(rockDetail, rockSampler, p.xy + vec2f(0.07, 0.83), layer, fx.xy, fy.xy); }
  return r;
}

// The march: along `dir` from `entry` metres from the eye (where the ray
// enters the mesh's shell); the distance to the rock, and whether it was
// found.
// The rock's distance at `p` as the march takes it, its pixel's footprint
// `footprint`: the mass less the bands after the field's (`bakedBands`:
// crags of 4.6 and 9.2 a metre, pits of 7), each fading in from two
// footprints to five and from a quarter footprint tall to half
// (`rockDisplacement`'s weights), heights alone. Written out for these
// three, its arithmetic the least (and the mass, apart): the march is bound by it. Far from
// the rock (more than the bands can lift it by, and a little), the mass
// less that most is near enough, and none of them is read.
fn marchDistance(p : vec3f, footprint : f32) -> vec2f {
  let mass = massAt(p);
  if (mass > 0.06) { return vec2f(mass - 0.045, mass); }
  let inv = 1.0 / footprint;
  // (Each band's weight: by its length, from 2 footprints to 5; by its
  // height, from a quarter footprint to a half.)
  let l = clamp((vec3f(1.0 / 4.6, 1.0 / 9.2, 1.0 / 7.0) * inv - 2.0) * (1.0 / 3.0), vec3f(0.0), vec3f(1.0));
  let a = clamp((vec3f(0.03, 0.014, 0.012) * inv - 0.25) * 4.0, vec3f(0.0), vec3f(1.0));
  let w = l * l * (3.0 - 2.0 * l) * a * a * (3.0 - 2.0 * a) * vec3f(0.03, 0.014, 0.012);
  var lift = 0.0;
  if (w.x > 0.0) {
    let k = 1.0 - abs(bandNoise(p * 4.6 + vec3f(7.0, 13.0, 3.0) * 4.0).x);
    lift += w.x * k * k;
  }
  if (w.y > 0.0) {
    let k = 1.0 - abs(bandNoise(p * 9.2 + vec3f(7.0, 13.0, 3.0) * 5.0).x);
    lift += w.y * k * k;
  }
  if (w.z > 0.0) {
    let t = clamp((bandNoise(p * 7.0 + vec3f(7.0, 13.0, 3.0) * 6.0).x - 0.35) * 2.5, 0.0, 1.0);
    lift -= w.z * t * t * (3.0 - 2.0 * t);
  }
  return vec2f(mass - lift, mass);
}

fn marchRock(dir : vec3f, entry : f32) -> vec2f {
  // The march: in from the mass's mesh (inflated to hold the rock), along
  // the view, to where the mass less its detail is first under the pixel's
  // footprint, the detail's bands each fading in from two footprints to
  // five. Missing it (the mesh's shell held only air there), the pixel is
  // not the rock's.
  // Through the mesh's shell, until the ray is out of it again (the
  // mass's field more than the shell's inflation away: the mesh is that
  // level of it): each step the rock's distance (the detail's taller bands
  // with the mass), but at least a few millimetres; where a step crosses
  // into the rock, the crossing found between its two ends. However the
  // ray grazes the rock, it goes on until it is out.
  var march = entry;
  var hit = false;
  var before = march;
  var hBefore = 1.0;
  // (The closest the ray has come to the rock, and where.)
  var closest = 1e5;
  var closestAt = march;
  var exited = false;
  for (var k = 0; k < 40; k++) {
    let p = toWorld(dir * march);
    let footprint = march * frame.camera.w;
    let found = marchDistance(p, footprint);
    let h = found.x;
    if (march > entry && found.y > reefShell + 0.01) { exited = true; break; }
    if (h < 0.5 * footprint) {
      // Crossed (or at it): the crossing, between the last two points,
      // by two steps of the secant, keeping it bracketed.
      if (march > entry && h < 0.0) {
        var a = before;
        var ha = hBefore;
        var b = march;
        var hb = h;
        for (var r = 0; r < 2; r++) {
          let m = a + (b - a) * ha / max(ha - hb, 1e-6);
          let q = toWorld(dir * m);
          let hm = marchDistance(q, m * frame.camera.w).x;
          if (hm > 0.0) { a = m; ha = hm; } else { b = m; hb = hm; }
        }
        march = a + (b - a) * ha / max(ha - hb, 1e-6);
      }
      hit = true;
      break;
    }
    if (h < closest) { closest = h; closestAt = march; }
    before = march;
    hBefore = h;
    // (Bold steps: the field is no true distance, changing more slowly
    // than one, so a step of what it says is too timid; a crossing
    // overstepped is found again between the steps' ends.)
    // (And the least step grows as the march goes on: a ray skimming the
    // rock, its distance tiny all along, still gets through.)
    march += max(h * 1.6, max(footprint, 0.004 + 0.002 * f32(k)));
  }
  // A ray out of steps without leaving the shell has skimmed the rock: if
  // it came within a centimetre or two, it is the rock's, where it came
  // closest (its silhouette), not a crack to what is behind.
  if (!hit && !exited && closest < 0.015 + 2.0 * closestAt * frame.camera.w) {
    march = closestAt;
    hit = true;
  }
  return vec2f(march, select(0.0, 1.0, hit));
}

@fragment fn fs(in : Out) -> Marched {
  // The envelope meshes alone (an overlay): each triangle flat, lit by
  // its own facing, at the mesh's own depth.
  let facet = normalize(cross(dpdx(in.relative), dpdy(in.relative)));
  if (frame.reefDims.w > 0.5) {
    let n = select(facet, -facet, dot(facet, in.relative) > 0.0);
    return Marched(vec4f(n, 1.0), vec4u(bitcast<u32>(length(in.relative)), 0u, 0u, 0u), in.position.z);
  }
  let dir = normalize(in.relative);
  let start = length(in.relative);
  let found = marchRock(dir, start);
  var march = found.x;
  let hit = found.y > 0.5;
  // The finer bands, a few millimetres at most, are not marched: at the
  // crossing the march found (with the taller three), they are evaluated
  // once, and the point moved along the ray by what they lift or sink the
  // rock there (a step of Newton's, as parallax mapping corrects). The
  // same evaluation gives the normal: every band at least a footprint long.
  let coarseAt = toWorld(dir * march);
  let finer = rockDisplacement(coarseAt, march * frame.camera.w, 1.0, 3.0, bakedBands + 3, detailBandCount);
  let along = max(dot(-dir, normalize(in.normal)), 0.3);
  march = march - finer.height.x / along;
  let tall = rockDisplacement(toWorld(dir * march), march * frame.camera.w, 1.0, 3.0, bakedBands, bakedBands + 3);
  var detail : Detail;
  detail.height = tall.height + finer.height;
  detail.fine = tall.fine + finer.fine;
  if (!hit) { discard; }
  let rel = dir * march;
  let world = toWorld(rel);
  let dist = march;
  // The mass's normal (the mesh's, smooth), bent by the detail's slope:
  // every band at least a footprint long, fading in from one to three.
  // (The mesh's normal is the inflated mass's, smooth: the field's own
  // bands, the crags and domes and pits, put back, exactly.)
  // (The field's own gradient at the rock, its bands with it: the same
  // from wherever the point is seen. Not the mesh's normal, which is
  // where the ray entered the shell, a hand out, and so another point of
  // it for each way the rock is looked at: everything that goes by the
  // normal slid over the rock as the camera moved. Differences over more
  // than half a cell, so smooth across the cells.)
  let massNormal = fieldNormal(world);
  let geometric = normalize(massNormal - (detail.height.yzw - massNormal * dot(massNormal, detail.height.yzw)));
  // The normal materials go by: the mass's, and the crags', domes' and
  // pits' of ten centimetres and more (the march's own), which are whole
  // at any distance they show at: not the finer bands', which fade in as
  // the camera comes near, and would move the sand and growth with it.
  let standing = normalize(massNormal - (tall.height.yzw - massNormal * dot(massNormal, tall.height.yzw)));
  let clip = frame.viewProj * vec4f(rel, 1.0);
  return Marched(vec4f(geometric, in.ao),
                 vec4u(bitcast<u32>(march), pack2x16float(vec2f(detail.fine, in.shadow)),
                       pack2x16float(octEncode(standing)), 0u),
                 clip.z / clip.w);
}

// The full-screen pass's vertices: one triangle over the screen.
@vertex fn vsShade(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {
  let xy = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  return vec4f(xy * 2.0 - 1.0, 0.0, 1.0);
}

// The world's step from this pixel's point on the rock (`rel`, from the
// eye, its normal `n`) to where the ray through a pixel along (`along`,
// in pixels, x and y) meets the plane of the rock there: the footprint
// the tiles' reads are filtered by. (Not the screen's differences: a
// neighbour across the rock's silhouette is not on it.)
fn pixelStep(ndc : vec2f, along : vec2f, rel : vec3f, n : vec3f) -> vec3f {
  let to = ndc + along * 2.0 / frame.screen.xy;
  let d = normalize(frame.forward.xyz + frame.right.xyz * (to.x * frame.right.w)
                    - frame.up.xyz * (to.y * frame.up.w));
  let reach = dot(rel, n) / min(dot(d, n), -0.05);
  let step = d * reach - rel;
  // (Held to a few pixels' worth, along the grazing.)
  let most = 8.0 * length(rel) * frame.camera.w;
  return step * min(1.0, most / max(length(step), 1e-9));
}

// The rock shaded, once a pixel, from what its march found.
@fragment fn fsShade(@builtin(position) position : vec4f) -> @location(0) vec4f {
  let pixel = vec2i(position.xy);
  let found = textureLoad(marchedFound, pixel, 0);
  if (found.x == 0u) { discard; }
  let surface = textureLoad(marchedSurface, pixel, 0);
  let ndc = (position.xy / frame.screen.xy) * 2.0 - 1.0;
  let dir = normalize(frame.forward.xyz + frame.right.xyz * (ndc.x * frame.right.w)
                      - frame.up.xyz * (ndc.y * frame.up.w));
  let march = bitcast<f32>(found.x);
  let packed = unpack2x16float(found.y);
  let geometric = normalize(surface.xyz);
  // The envelope meshes alone (an overlay): each triangle flat, lit by
  // its own facing.
  if (frame.reefDims.w > 0.5) {
    let lit = 0.25 + 0.6 * max(dot(geometric, frame.sun.xyz), 0.0) + 0.15 * max(geometric.y, 0.0);
    return vec4f(vec3f(0.85, 0.62, 0.42) * lit, 1.0);
  }
  let rel = dir * march;
  let world = toWorld(rel);
  let dist = march;
  let fine = packed.x;
  let vertexShadow = packed.y;
  let vertexAo = surface.w;
  let mass = octDecode(unpack2x16float(found.z));
  let stepX = pixelStep(ndc, vec2f(1.0, 0.0), rel, mass);
  let stepY = pixelStep(ndc, vec2f(0.0, 1.0), rel, mass);
  var n = geometric;
  var w = pow(abs(mass), vec3f(4.0));
  w = w / (w.x + w.y + w.z);
  // The detail tile's weights sharper: a plane seen slantwise stretches
  // it into streaks, so each is read only where it is nearly square on.
  // (By the smoothed normal: the mesh's own faces, seen from above,
  // are near-rectangles, and weights by them would show each one.)
  var wd = pow(max(abs(mass) - 0.35, vec3f(0.0)), vec3f(6.0));
  wd = wd / max(wd.x + wd.y + wd.z, 1e-6);
  let near = 1.0 - smoothstep(6.0, 22.0, dist);
  // The sky the rock leaves it: per pixel near, the vertices' far off.
  var ao = vertexAo;
  if (dist < 12.0) {
    ao = mix(rockOcclusion(world, mass), ao, smoothstep(8.0, 12.0, dist));
  }
  // Three scales of noise over the rock, a couple of metres to a few
  // centimetres: where its covers lie, and the knobs of the coral heads.
  let large = triplanar(world * 0.55 + 3.0, w);
  let mid = triplanar(world * 1.7 + 11.0, w);
  let smallG = triplanarGrad(world * 6.0 + 21.0, 6.0, w);
  let small = smallG.x;
  let knobs = 1.0 - abs(small);
  // The detail tile, from its three planes: the surface's slope, cavity
  // and height; its brightness, crust and grit.
  let tp = world / rockTile;
  let fx = stepX / rockTile;
  let fy = stepY / rockTile;
  let s0 = detailPlanes(tp, fx, fy, wd, 0);
  let s1 = detailPlanes(tp, fx, fy, wd, 1);
  let sx = (s0.x.xy - 0.5) * 4.0;
  let sy = (s0.y.xy - 0.5) * 4.0;
  let sz = (s0.z.xy - 0.5) * 4.0;
  let detailSlope = vec3f(0.0, sx.x, sx.y) * wd.x + vec3f(sy.x, 0.0, sy.y) * wd.y
    + vec3f(sz.x, sz.y, 0.0) * wd.z;
  let cavity = s0.x.z * wd.x + s0.y.z * wd.y + s0.z.z * wd.z;
  // (The height the sand fills to, read at a level of the tile's mips
  // that does not change with the view: features of a few millimetres,
  // or the pixel's own, if wider (beyond ten metres or so). By the
  // pixel's alone, the sand's edges would move as the camera did, the
  // height under them averaged over more of the tile or less.)
  let riseLod = max(4.0, log2(max(length(stepX), length(stepY)) / (rockTile / 1024.0)));
  var rise = 0.0;
  if (wd.x > 0.02) { rise += wd.x * textureSampleLevel(rockDetail, rockSampler, tp.yz + vec2f(0.31, 0.17), 0, riseLod).w; }
  if (wd.y > 0.02) { rise += wd.y * textureSampleLevel(rockDetail, rockSampler, tp.xz + vec2f(0.63, 0.41), 0, riseLod).w; }
  if (wd.z > 0.02) { rise += wd.z * textureSampleLevel(rockDetail, rockSampler, tp.xy + vec2f(0.07, 0.83), 0, riseLod).w; }
  let tone = s1.x * wd.x + s1.y * wd.y + s1.z * wd.z;
  // Where it meets the sand: how high above the sand under it (the
  // seabed's, its moat and tails and all).
  // (The open floor's height and the seabed's map's, apart: the floor
  // normal below takes its slope from them with two more of each.)
  let floorOpen = baseHeight(world.xz);
  let floorBed = seabedAt(world.xz);
  let above = world.y - (floorOpen + floorBed.z);
  // Sand-blasted: a hand or two up from the sand the surge throws sand at
  // it, and it is worn pale and bare, nothing growing; ragged, higher where
  // the rock juts out.
  // (Its top edge wanders: up and down by a hand or two around the rock,
  // following its lumps, ragged at the edge; and in patches there is none,
  // growth come down to the sand where the surge is kind.)
  let blastHeight = 0.28 + 0.2 * large + 0.12 * mid + 0.06 * small;
  let blastPatches = smoothstep(-0.35, 0.15, triplanar(world * 0.9 + 61.0, w));
  let blasted = (1.0 - smoothstep(blastHeight - 0.12, blastHeight + 0.04, above + 0.04 * small))
    * blastPatches;
  // The seam's zone: the bottom of the rock, where it turns into the
  // sand. At the contact it is the floor, its sand, its normal, its
  // light; a ragged hand or so up, wholly the rock; between, a smooth
  // blend of the two, so nothing changes at a line.
  let seam = 1.0 - smoothstep(0.0, 0.3, above + 0.06 * small + 0.04 * mid);
  // The rock's bands the mesh here does not hold (shaders/rock.wgsl),
  // each until it is smaller than the pixel: a height, whose slope bends
  // the normal and whose hollows are darker.
  // (The detail's finest bands' hollows darker, below.)
  let erosion = fine;
  let close = 1.0;
  // The bump: the coral heads' knobs (exact, from the noise), the finer
  // bands, and the tile's own slope; held to a sane tilt.
  var slope = 0.8 * detailSlope;
  slope = slope * min(1.0, 1.5 / max(length(slope), 1e-6));
  // The material. Under it all, old limestone, pale and a little warm;
  // over it, in patches a hand to a metre across, their edges ragged:
  // coralline algae's crusts, pink to mauve, where the light is good;
  // algal turf, olive and brown, the commonest cover of a reef's rock;
  // bleached patches of dead coral, newly bare;
  // dark sponge and sea squirts in the shade;
  // and none of them where the sand blasts it.
  let up = clamp(mass.y, -1.0, 1.0);
  // (Roughened by noise a hand across, not by the detail tile, whose
  // millimetres read back at this scale only as its mip levels' means.)
  let ragged = 0.35 * small + 0.25 * triplanar(world * 3.3 + 47.0, w);
  let living = 1.0 - 0.7 * blasted;
  var albedo = vec3f(0.58, 0.55, 0.48);
  let turf = smoothstep(-0.35, 0.35, large + 0.4 * mid + ragged) * living;
  albedo = mix(albedo, mix(vec3f(0.33, 0.33, 0.16), vec3f(0.4, 0.31, 0.2), smoothstep(-0.6, 0.6, mid + ragged)),
               turf * 0.8);
  let coralline = smoothstep(0.0, 0.6, mid - 0.5 * large + ragged) * smoothstep(-0.4, 0.3, up) * living;
  albedo = mix(albedo, mix(vec3f(0.68, 0.43, 0.52), vec3f(0.55, 0.39, 0.56), smoothstep(-0.5, 0.5, small)),
               coralline * 0.75 * mix(0.7, 1.0, tone.y));
  let bare = smoothstep(0.45, 0.85, small + 0.4 * mid + 0.3 * ragged) * (1.0 - coralline);
  albedo = mix(albedo, vec3f(0.76, 0.74, 0.68), bare * 0.6);
  let sponge = smoothstep(0.4, 0.9, -mid - 0.3 * small + 0.2 * ragged)
    * (1.0 - smoothstep(0.55, 0.85, ao)) * living;
  albedo = mix(albedo, vec3f(0.42, 0.18, 0.12), sponge * 0.7);
  // Close up, the coral it was: the tile's brightness and grit, darker in
  // its cavities; far off, their means.
  // (The finer bands' hollows darker, their crags lighter.)
  albedo = albedo * mix(1.0, clamp(0.75 + 18.0 * erosion, 0.55, 1.15), close);
  albedo = albedo * (0.7 + 0.6 * tone.x) * (0.9 + 0.2 * tone.z)
    * clamp(0.45 + 1.1 * cavity, 0.4, 1.1);
  // Sand: settled where the rock is flat enough to hold it, and banked
  // against its foot, filling the low places of its surface first (the
  // tile's height), so that its edge follows the rock's own pits and
  // ridges.
  let settles = max(smoothstep(0.8, 0.95, up) * smoothstep(0.15, 0.3, large + 0.3 * small),
                    (1.0 - smoothstep(0.0, 0.14, above + 0.05 * small)) * smoothstep(-0.3, 0.3, up));
  let level = 0.95 * settles;
  // And the last few centimetres up from the floor all sand, whatever
  // way they face: banked against the rock, the floor's own surface
  // running on up it, so that the two meet sand to sand, not in a line.
  // (Its sand edge a little below the normal's: the sand thins out up
  // the rock, in its low places last, the tile's height.)
  let banked = 1.0 - smoothstep(0.1, 0.28, above + 0.06 * small + 0.04 * mid + 0.1 * (rise - 0.5));
  let sand = max((1.0 - smoothstep(level - 0.06, level + 0.02, rise)) * step(0.01, settles), banked);
  // (Read as the floor reads it, through its grid of triangles, so that
  // the tile's repeating does not show: on the plane the face is most
  // nearly square to.)
  let gx = stepX;
  let gy = stepY;
  // Its colour and its grains' size the floor's at the foot (the
  // seabed's map's moat and tails), so that the two are one sand.
  let sorting = sandSorting(floorBed);
  if (sand > 0.0) {
    var grain : vec4f;
    if (wd.y >= wd.x && wd.y >= wd.z) {
      grain = grainsAt(world.xz, gx.xz, gy.xz, sorting, 0.0);
    } else if (wd.x >= wd.z) {
      grain = grainsAt(world.zy + 3.7, gx.zy, gy.zy, sorting, 0.0);
    } else {
      grain = grainsAt(world.xy + 5.3, gx.xy, gy.xy, sorting, 0.0);
    }
    albedo = mix(albedo, sandColour(floorBed, grain.a, 0.5), sand);
    slope = mix(slope, vec3f(0.0), sand * 0.8);
  }
  n = normalize(n - (slope - n * dot(n, slope)));
  // The normal across the seam: the floor's at the contact (its lip and
  // all, so the two meet with the same normal, so the same light), the
  // rock's own a hand up, blended smoothly between.
  if (seam > 0.0) {
    // (The seabed's map's slope, its lip and its moat, by forward
    // differences a few centimetres along: texture reads. The open
    // floor's own slope, gentle, a few degrees, is left out: its noise
    // costs much, read so in every pixel of the seam.)
    let e = 0.04;
    let fs = vec2f(seabedAt(world.xz + vec2f(e, 0.0)).z - floorBed.z,
                   seabedAt(world.xz + vec2f(0.0, e)).z - floorBed.z) / e;
    let floorNormal = normalize(vec3f(-fs.x, 1.0, -fs.y));
    let k = seam * seam * (3.0 - 2.0 * seam);
    n = normalize(mix(n, floorNormal, k));
  }
  // In the sky's light, the sand's own shade too: the rock near the floor
  // sees less of the sky, the more so facing down or along it.
  let floorShade = mix(mix(0.35, 0.6, max(up, 0.0)), 1.0, smoothstep(0.0, 0.5, above));
  // The light: the sky's, as much as the rock lets in; the sun's through
  // the caustics where the sun's ray through here meets the surface, the
  // swell's slosh and bending, the clouds and the floating litter, taken
  // by the water on its way down; where the rock does not shade itself.
  let sun = frame.sun.xyz;
  let t = frame.screen.z;
  let toSurface = max(frame.water.x - world.y, 0.0) / max(sun.y, 0.1);
  var onSurface = world.xz + sun.xz * toSurface;
  // (The swell found once, its four waves' sines and cosines the dearest
  // of the light's sums. What floats taken where the sand takes it, so
  // the two meet in the same shade; and, as there, near only.)
  let swell = swellAt(onSurface, t);
  var floating = 0.0;
  if (dist < 12.0) {
    floating = debrisAt(onSurface, swell.offset, t, 0.004 + toSurface * 0.0093).x;
  }
  let bending = swellBendingOf(swell, toSurface);
  onSurface -= swell.offset + bending.xy;
  let moments = frame.caustic.z;
  let moment = fract(t / frame.caustic.y) * moments;
  let layer = i32(floor(moment));
  let next = (layer + 1) % i32(moments);
  let uv = onSurface / frame.caustic.x;
  let blur = vec2f(max(toSurface * 0.0093, dist * frame.camera.w) / frame.caustic.x);
  let gathered = mix(textureSampleGrad(caustics, rippleSampler, uv, layer, vec2f(blur.x, 0.0), vec2f(0.0, blur.y)).rgb,
                     textureSampleGrad(caustics, rippleSampler, uv, next, vec2f(blur.x, 0.0), vec2f(0.0, blur.y)).rgb,
                     fract(moment)) * causticBrightest;
  let focus = mix(vec3f(1.0), gathered, frame.water.y) * bending.z;
  // (The sun's light is the floor's: above it, less water has taken it.)
  let down = exp(frame.extinct.rgb * max(world.y, 0.0) / max(sun.y, 0.1));
  // (Marched where the vertices' shadow changes, and blended into theirs
  // toward where it does not, so that there is no edge where it starts.)
  var shadow = vertexShadow;
  let changing = smoothstep(0.0, 0.08, min(shadow, 1.0 - shadow)) * (1.0 - smoothstep(12.0, 15.0, dist));
  if (changing > 0.0) { shadow = mix(shadow, rockShadow(world, mass), changing); }
  // (The banked sand lit as the floor it continues is: by the seabed's
  // map, its sky and its sun, so that the two meet without a step.)
  let floorLit = floorBed;
  // (The floor's shadow toward the contact; the rock's own above, which
  // under an overhang the floor's map, a hand out, does not know.)
  shadow = mix(shadow, min(shadow + 0.3, floorLit.y), seam);
  let shade = cloudShade(world, t) * (1.0 - 0.85 * floating) * shadow;
  // (In the seam, the sand's rough diffuse, as the floor is lit.)
  let diffuse = mix(max(dot(n, sun), 0.0), roughDiffuse(n, sun, -dir, 0.5), seam);
  let skySeen = mix(ao * floorShade * (0.55 + 0.45 * up), floorLit.x, seam);
  let sky = frame.skylight.rgb * skySeen;
  let light = sky + frame.sunlight.rgb * diffuse * focus * down * shade;
  return vec4f(fogged(albedo * light, rel), 1.0);
}
