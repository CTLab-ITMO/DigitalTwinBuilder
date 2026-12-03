#[compute]
#version 450

const float PI = 3.1415926;

layout(push_constant, std430) uniform Params {
    int run_mode;
    float radius;
    float smoothing_radius;
    float gravity;
    float default_density;
    float pressure_multiply;
    float damping;
    uint  count;          // pool capacity
    uint  hash_size;
    float mass;
    float delta;
    float _length;
    float width;
    float height;
    float viscosity_multiplier;
    float mouse_x;        // phase slot: 0 espresso, 1 water
    uint  prev_active_count; // pool size before this frame's spawns
    float jet_spawn_x;
    float jet_spawn_y;
    float jet_spawn_z;
    float cup_cx;
    float cup_cz;
    float cup_r;
    float cup_bottom;
    float cup_rim;
    uint  active_count;   // particles currently alive (0..count)
    float jitter;
    float jet_pour_speed;
    // Base/floor slab: the machine base the cup stands on, as a rectangle on the
    // cup's vertical axis -- top face at floor_y, half-extents floor_hx/floor_hz
    // (x/z), centered on cup_cx/cup_cz. floor_y below FLOOR_OFF means the scene
    // has no base and the floor is inactive. Kept to three floats: the push
    // constant block must stay within the 128-byte Vulkan minimum.
    float floor_y;
    float floor_hx;
    float floor_hz;
    // Pad to 128 B. Godot reflects the push-constant block rounded up to a
    // 16-byte multiple, so a 124-byte block (31 fields) is rejected as "requires
    // 128 bytes, supplied 124". The 128 B size is exactly the Vulkan minimum
    // maxPushConstantsSize, so this stays portable.
    float _pad;
} pc;

layout(set = 0, binding = 0, std430) restrict buffer ParticleBuffer {
    vec4 positions[]; // xyz position, w = state: 0 dead, 1 pool, 2 jet
}  particleBuf;

layout(set = 0, binding = 1, std430) restrict buffer PredictedBuffer {
    vec3 pred_positions[];
}  predictedBuf;

layout(set = 0, binding = 2, std430) restrict buffer VelocityBuffer {
    vec4 velocity[]; // xyz velocity, w = phase: 0 espresso, 1 water
}  velocityBuf;

layout(set = 0, binding = 3, std430) restrict buffer DensityBuffer {
    float density[];
} densityBuf;

layout(set = 0, binding = 4, std430) restrict buffer HashCountBuffer {
    uint hash_count[];
}  hashCountBuf;

layout(set = 0, binding = 5, std430) restrict buffer PrefSumHashBuffer {
    uint pref_sum_hash_count[];
}  prefSumHashBuf;

layout(set = 0, binding = 7, std430) restrict buffer PrefSumHashBuffer2 {
    uint pref_sum_hash_count[];
}  prefSumHashBuf2;

layout(set = 0, binding = 6, std430) restrict buffer HashIndexBuffer {
    uint hash_indexes[];
} hashIndexBuf;

layout(set = 0, binding = 9, std430) restrict buffer ForceBuffer {
    vec3 forces[];
};

layout(set = 0, binding = 10, std430) restrict buffer MultiMeshBuffer {
    float instances[];
};

// --- analytic cup SDF ------------------------------------------------------

float sdf_cup(vec3 p) {
    float dx = p.x - pc.cup_cx;
    float dz = p.z - pc.cup_cz;
    float r = sqrt(dx * dx + dz * dz);
    float d_out = r - pc.cup_r;            // inside is negative
    float d_bottom = pc.cup_bottom - p.y;  // above bottom is negative
    // Open top: a real cup has no lid. Above the rim the surrounding is air, so
    // overfilled liquid runs over the lip instead of being capped by an
    // invisible ceiling (which let the pool pile up and then vanish at
    // rim+0.5). Below the rim the radial wall and floor still contain it.
    if (p.y > pc.cup_rim) {
        return -1.0; // free space above the rim
    }
    return max(d_out, d_bottom);
}

vec3 sdf_cup_normal(vec3 p) {
    float e = 0.001;
    return normalize(vec3(
        sdf_cup(p + vec3(e, 0, 0)) - sdf_cup(p - vec3(e, 0, 0)),
        sdf_cup(p + vec3(0, e, 0)) - sdf_cup(p - vec3(0, e, 0)),
        sdf_cup(p + vec3(0, 0, e)) - sdf_cup(p - vec3(0, 0, e))
    ));
}

// --- base slab -------------------------------------------------------------

bool floor_on() {
    return pc.floor_y > -1.0e7;
}

// The base slab is a rectangle whose top face sits at floor_y, centered on the
// cup's axis. Only the top is modelled: liquid that lands here pools on it,
// while a bead that runs off the footprint falls past and is culled.
bool over_floor(vec3 p, float margin) {
    return abs(p.x - pc.cup_cx) <= pc.floor_hx + margin &&
           abs(p.z - pc.cup_cz) <= pc.floor_hz + margin;
}

// Lift a particle out of the base slab and stop its downward motion. Returns
// true on contact, i.e. a bead that would have fallen through the machine base
// now rests on its top face.
bool resolve_floor(inout vec3 pos, inout vec3 vel, float margin) {
    if (!floor_on() || !over_floor(pos, margin)) return false;
    if (pos.y >= pc.floor_y + margin) return false;
    pos.y = pc.floor_y + margin;
    if (vel.y < 0.0) vel.y = -vel.y * 0.1; // low restitution, like the walls
    return true;
}

// --- particle pool helpers -------------------------------------------------

bool is_alive(uint i) {
    return i < pc.active_count;
}

bool is_jet(uint i) {
    return particleBuf.positions[i].w >= 1.5;
}

bool is_pool(uint i) {
    return particleBuf.positions[i].w < 1.5;
}

// --- rendering -------------------------------------------------------------

vec3 phase_color(uint phase) {
    // espresso brown, water amber
    return mix(vec3(0.45, 0.24, 0.10), vec3(0.85, 0.60, 0.30), float(phase));
}

void draw_sphere(uint i) {
    vec4 pos = particleBuf.positions[i];
    instances[16 * i + 3] = pos.x;
    instances[16 * i + 7] = pos.y;
    instances[16 * i + 11] = pos.z;

    vec3 col = phase_color(uint(velocityBuf.velocity[i].w));
    instances[16 * i + 12] = col.x;
    instances[16 * i + 13] = col.y;
    instances[16 * i + 14] = col.z;
    instances[16 * i + 15] = 1.0;
}

// --- kernels ---------------------------------------------------------------

float scale2 = 45 / (pow(pc.smoothing_radius, 6) * PI);
float derivative_spiky_pow3(float dst)
{
    if (dst <= pc.smoothing_radius)
    {
        float v = pc.smoothing_radius - dst;
        return -v * v * scale2;
    }
    return 0;
}

float mult1 = 315.0 / (64.0 * PI * pow(pc.smoothing_radius, 9.0));
float mult2 = pow(pc.smoothing_radius, 2);
float density_kernel(float d) {
    if (d >= pc.smoothing_radius) return 0;
    return mult1 * pow(mult2 - d * d, 3.0);
}

float scale = 45 / (pow(pc.smoothing_radius, 6) * PI);
float viscosity_kernel(float dst) {
    if (dst <= pc.smoothing_radius)
    {
        float v = pc.smoothing_radius - dst;
        return v * scale;
    }
    return 0;
}

float density_derivative(float d) {
    return derivative_spiky_pow3(d);
}

float density_to_pressure(float rho) {
    return max(0, (rho - pc.default_density) * pc.pressure_multiply);
}

// --- spatial hash ----------------------------------------------------------

uvec3 coord_to_cell_pos(vec3 pos) {
    ivec3 ip = ivec3(floor(pos / pc.smoothing_radius));
    return uvec3(ip);
}

uint cell_hash(uvec3 cell) {
    uint a = uint(cell.x) * 73856093u;
    uint b = uint(cell.y) * 19349663u;
    uint c = uint(cell.z) * 83492791u;
    return a + b + c;
}

uint get_cell_count(uint h) {
    return hashCountBuf.hash_count[h];
}

void clear_hash_buffer(uint i) {
    hashCountBuf.hash_count[i] = 0;
    prefSumHashBuf.pref_sum_hash_count[i] = 0;
    prefSumHashBuf2.pref_sum_hash_count[i] = 0;
}

void fill_hash_count_buffer(uint i) {
    uint h = cell_hash(coord_to_cell_pos(predictedBuf.pred_positions[i])) % pc.hash_size;
    atomicAdd(hashCountBuf.hash_count[h], 1u);
    atomicAdd(prefSumHashBuf.pref_sum_hash_count[h], 1u);
}

void fill_hash_indexes(uint i) {
    uint h = cell_hash(coord_to_cell_pos(predictedBuf.pred_positions[i])) % pc.hash_size;
    uint val = atomicAdd(prefSumHashBuf2.pref_sum_hash_count[h], -1u);
    hashIndexBuf.hash_indexes[val - 1u] = i;
}

void compute_density(uint j) {
    vec3 pos_j = predictedBuf.pred_positions[j];
    float rho = 0.0;
    uvec3 base = coord_to_cell_pos(pos_j);
    for (int dx = -1; dx <= 1; ++dx) {
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dz = -1; dz <= 1; ++dz) {
                uvec3 cell = base + uvec3(dx, dy, dz);
                uint h = cell_hash(cell) % pc.hash_size;
                uint start = prefSumHashBuf.pref_sum_hash_count[h] - 1;
                uint cnt = get_cell_count(h);
                for (uint k = 0u; k < cnt; ++k) {
                    uint i = hashIndexBuf.hash_indexes[start - k];
                    float d = length(predictedBuf.pred_positions[i] - pos_j);
                    rho += density_kernel(d);
                }
            }
        }
    }
    densityBuf.density[j] = rho;
}

void compute_force(uint j) {
    vec3 pos_j = predictedBuf.pred_positions[j];
    float rho_j = max(densityBuf.density[j], 0.001);

    float Pj = density_to_pressure(rho_j);
    vec3 force = vec3(0.0);
    uvec3 base = coord_to_cell_pos(pos_j);
    vec3 viscosity_force = vec3(0.0);
    for (int dx = -1; dx <= 1; ++dx) {
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dz = -1; dz <= 1; ++dz) {
                uvec3 cell = base + uvec3(dx, dy, dz);
                uint h = cell_hash(cell) % pc.hash_size;
                uint start = prefSumHashBuf.pref_sum_hash_count[h] - 1;
                uint cnt = get_cell_count(h);
                for (uint k = 0u; k < cnt; ++k) {
                    uint i = hashIndexBuf.hash_indexes[start - k];
                    if (i == j) continue;
                    float rho_i = max(0.001, densityBuf.density[i]);

                    vec3 rij = predictedBuf.pred_positions[i] - pos_j;
                    float d = length(rij);
                    float slope = density_derivative(d);
                    vec3 dir;
                    if (d > 0.0) {
                        dir = rij / d;
                    } else {
                        dir = vec3(i - 2 * j, i + 3 * j, j - i);
                        dir = dir / length(dir);
                    }
                    float Pi = density_to_pressure(rho_i);

                    viscosity_force += (velocityBuf.velocity[i].xyz - velocityBuf.velocity[j].xyz) * viscosity_kernel(d) / rho_i;
                    force += (Pj / (rho_j * rho_j) + Pi / (rho_i * rho_i)) * dir * slope;
                }
            }
        }
    }
    forces[j] = force + pc.viscosity_multiplier * viscosity_force / rho_j;
}

void predict(uint id, float delta) {
    predictedBuf.pred_positions[id] = particleBuf.positions[id].xyz + velocityBuf.velocity[id].xyz * delta;
}

// --- integration -----------------------------------------------------------

void correct_pool(uint id, float delta) {
    vec3 pos = particleBuf.positions[id].xyz;
    vec3 vel = velocityBuf.velocity[id].xyz;

    vec3 F = forces[id];
    vel += F * delta;
    vel -= vec3(0.0, pc.gravity, 0) * delta;
    // Pool damping. The pressure response is stiff, so without this settled
    // particles keep jittering and rebounding off the walls. `damping` was
    // already passed as a push constant but never actually used.
    vel /= (1.0 + pc.damping * delta);

    vec3 move_vec = vel * delta;
    float cell_size = pc.radius * 0.5;
    int steps = int(length(move_vec) / cell_size) + 1;
    if (steps > 16) {
        steps = 16;
        move_vec = vel * delta; // clamp effective step distance
    }

    // Fluid lives where sdf_cup < 0 (inside the cavity); the wall is the
    // sdf_cup == 0 surface. Keep each pool particle at least `margin` inside
    // it. The previous version tested dist < 0 -- i.e. "inside the fluid" --
    // as if it were a wall hit, then resolved the particle to sdf_cup >= 0,
    // which ejected the whole pool straight out of the cup.
    float margin = pc.radius;

    vec3 pred_pos = pos;
    for (int i = 0; i < steps; i++) {
        pred_pos = pos + move_vec / float(steps);
        float dist = sdf_cup(pred_pos);
        // Collide only in the thin band around the wall (or just inside it).
        // `dist > -margin` alone also matched particles that had already
        // escaped the cup (dist > margin outside the wall), so a bead that ran
        // over the lip was pushed straight back in instead of falling away --
        // the pool could never spill. Above the rim sdf returns -1, so a bead
        // crosses the lip freely; once it is outside by more than `margin` it
        // free-falls and is culled below the cup (a visible spill).
        if (dist > -margin && dist < margin) {
            // Inward normal points toward decreasing sdf, i.e. back into the
            // fluid (sdf_cup_normal points outward, toward the cup material).
            vec3 normal = -sdf_cup_normal(pred_pos);
            float v_dot_n = dot(vel, normal);
            if (v_dot_n < 0.0) {
                // moving outward into the wall: cancel the outward component
                vel -= v_dot_n * normal;
                move_vec -= dot(move_vec, normal) * normal;
            }
            pos += move_vec / float(steps);
            // resolve back inside until clear of the wall by `margin`
            for (int r = 0; r < 4; r++) {
                pred_pos = pos;
                float d2 = sdf_cup(pred_pos);
                if (d2 <= -margin) break;
                pos += (-margin - d2) * sdf_cup_normal(pred_pos);
            }
        } else {
            pos += move_vec / float(steps);
        }
    }

    // Catch beads on the machine base: a pool particle that ran over the lip
    // and fell past the cup lands on the slab instead of free-falling through
    // it. Resolved here, on the integrated position, so the cull below sees the
    // lifted y (floor_y + margin > cup_bottom - 0.5) and keeps the particle.
    resolve_floor(pos, vel, margin);

    // kill spilled liquid that escaped the cup region (fell through/missed)
    if (pos.y < pc.cup_bottom - 0.5 || pos.y > pc.cup_rim + 0.5) {
        particleBuf.positions[id].w = 0.0; // dead
        return;
    }

    particleBuf.positions[id].xyz = pos;
    velocityBuf.velocity[id].xyz = vel;
}

void correct_jet(uint id, float delta) {
    vec3 pos = particleBuf.positions[id].xyz;
    vec3 vel = velocityBuf.velocity[id].xyz;

    // ballistic: gravity only
    vel -= vec3(0.0, pc.gravity, 0) * delta;
    pos += vel * delta;

    // transition to pool once inside the cup below the rim
    if (pos.y < pc.cup_rim && pos.y > pc.cup_bottom &&
        (pos.x - pc.cup_cx) * (pos.x - pc.cup_cx) + (pos.z - pc.cup_cz) * (pos.z - pc.cup_cz) < pc.cup_r * pc.cup_r) {
        particleBuf.positions[id].w = 1.0;
        particleBuf.positions[id].xyz = pos;
        return;
    }

    // Land on the machine base: a jet that missed the cup joins the pool on the
    // slab (w=1) and piles there instead of vanishing. Checked after the cup
    // entry above, so a bead that actually reaches the cup still becomes pool
    // inside it; only the ones that fall past land here.
    {
        float margin = pc.radius;
        if (resolve_floor(pos, vel, margin)) {
            particleBuf.positions[id] = vec4(pos, 1.0); // pool
            velocityBuf.velocity[id].xyz = vel;
            return;
        }
    }

    // missed the cup: kill below it
    if (pos.y < pc.cup_bottom - 0.5) {
        particleBuf.positions[id].w = 0.0;
        return;
    }

    particleBuf.positions[id].xyz = pos;
    velocityBuf.velocity[id].xyz = vel;
}

void correct(uint id, float delta) {
    if (is_jet(id)) {
        correct_jet(id, delta);
    } else {
        correct_pool(id, delta);
    }
}

void spawn_slot(uint i) {
    // Newly-activated slots [prev_active_count, active_count) get initialized
    // at the spout as ballistic jet particles. Deterministic hash jitter (no
    // RNG) plus a vertical stagger across the batch so a burst of spawns at
    // low fps reads as a continuous jet instead of a single dense clump.
    vec3 spout = vec3(pc.jet_spawn_x, pc.jet_spawn_y, pc.jet_spawn_z);
    float jx = (fract(sin(float(i) * 12.9898) * 43758.5453) - 0.5) * 2.0 * pc.jitter;
    float jz = (fract(sin(float(i) * 78.233) * 43758.5453) - 0.5) * 2.0 * pc.jitter;
    float batch = float(pc.active_count - pc.prev_active_count);
    float t = (batch > 0.0) ? float(i - pc.prev_active_count) / batch : 0.0;
    float fall = max(pc.jet_spawn_y - pc.cup_rim, 0.001);
    vec3 p = spout + vec3(jx, -t * fall * 0.6, jz);
    particleBuf.positions[i] = vec4(p, 2.0); // jet
    velocityBuf.velocity[i] = vec4(0, -pc.jet_pour_speed, 0, pc.mouse_x); // phase
}

layout(local_size_x = 256, local_size_y = 1, local_size_z = 1) in;
void main() {
    uint i = gl_GlobalInvocationID.x;
    switch (pc.run_mode) {
        case 0:
            if (i < pc.hash_size) {
                clear_hash_buffer(i);
            }
            break;
        case 1:
            // only pool particles enter the spatial hash; a ballistic jet must
            // not contribute density/mass, or the pool surface gets blasted
            // apart by the jet column's over-density
            if (i < pc.active_count && !is_jet(i)) {
                predict(i, pc.delta);
                fill_hash_count_buffer(i);
            }
            break;
        case 2:
            // must match case 1 exactly: jets are not in the hash, so they
            // must not consume a slot in the index list either
            if (i < pc.active_count && !is_jet(i)) {
                fill_hash_indexes(i);
            }
            break;
        case 4:
            if (i < pc.active_count && !is_jet(i)) {
                compute_density(i);
            }
            break;
        case 5:
            if (i < pc.active_count && !is_jet(i)) {
                compute_force(i);
            }
            break;
        case 6:
            if (i < pc.active_count) {
                correct(i, pc.delta);
                draw_sphere(i);
            }
            break;
        case 7:
            // only initialize slots newly activated this frame; otherwise every
            // frame would re-spawn ALL particles back at the spout.
            if (i >= pc.prev_active_count && i < pc.active_count) {
                spawn_slot(i);
            }
            break;
        case 8:
            // park every slot off-screen. clear() dispatches this once so the
            // cup visibly empties: the render pass writes nothing for dead
            // slots, so without it the pool keeps its last transforms. Parking
            // in the GPU buffer (rather than touching visible_instance_count)
            // keeps the multimesh CPU cache untouched, which is what was
            // clobbering the compute writes.
            if (i < pc.count) {
                instances[16 * i + 3] = 0.0;
                instances[16 * i + 7] = -1000.0;
                instances[16 * i + 11] = 0.0;
                instances[16 * i + 12] = 0.0;
                instances[16 * i + 13] = 0.0;
                instances[16 * i + 14] = 0.0;
                instances[16 * i + 15] = 0.0;
            }
            break;
    }
}
