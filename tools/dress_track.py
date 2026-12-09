"""Dress a track: ground, scenery and landmarks from one recipe.

    python tools/dress_track.py tracks/oval_plus.dress.toml [--preview]
    python tools/dress_track.py tracks/*.dress.toml --sound   # the sound stage only

A recipe (`tracks/<track>.dress.toml`) names the scene, its road splines and
what grows around them. From it this writes:

- `models/dress_<track>_terrain.glb`: a heightfield that runs under the road
  (a hand below its surface, banking and all), rises into the land's own
  shape away from it, and closes the horizon with a ring of hills. Its
  painted texture (meadow, mown lawn, fields, rock, snow, sand) is computed
  per pixel from height, slope and distance to the road.
- `models/dress_<track>_<n>.glb`: every scattered and placed prop, merged by
  region. Props share one palette texture (tools/generate_props.py), so a
  chunk is one draw call, plus one more if anything in it glows.
- Levels of detail in both (#56): the terrain in tiles, each at three grid
  densities, and each chunk at three prop details, as primitives of one mesh
  tagged with `extras.flint_lod` so the engine draws one level by distance.
  The recipe's `[lod]` table moves the switch distances (see lod_config).
- A block in the scene between `# >>> set dressing` and `# <<< set dressing`
  holding those models, the standalone props (signs, the gantry, the blimp)
  and point lights. Everything outside the block is left alone.
- In that block, a `camera_stage` entity: boxes round every prop that could
  hide the karts near the start/finish line, and the ground's heights there.
  chase_camera flies the countdown and the finish orbit round them, since
  the dressing has no colliders to raycast. `[camera_stage] reach` and
  `step` in the recipe size it (default 110 m round the line, every 3.5 m).
- A second block, between `# >>> sound stage` and `# <<< sound stage`: where
  the track sounds like a place (#82). Each group of grandstands (a
  `[[place]]` of them) is a placed crowd, `dress_crowd_<n>`, on the `world`
  bus; each tunnel (a `[[run]]` of a `tunnel_*` prop, or any run with a
  `room` mix) is a room in `dress_sound_stage`'s `sound_stage`, which
  sfx.rhai reads to turn the world bus's reverb up inside. The recipe's
  `[sound]` table tunes both (see sound_stage). `--sound` writes only this
  block, from the splines and the recipe, in a second.

None of it collides: physics only knows the road and walls, so the dressing
cannot trap a kart (see the memory note on off-track scenery). Needs numpy,
scipy, trimesh and Pillow.
"""

import io
import math
import os
import re
import sys
import tomllib

import numpy as np
from PIL import Image
from scipy.ndimage import map_coordinates, gaussian_filter
from scipy.spatial import cKDTree

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import generate_props as gp  # noqa: E402
import track_lib as tl  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BEGIN = "# >>> set dressing"
END = "# <<< set dressing"
SOUND_BEGIN = "# >>> sound stage"
SOUND_END = "# <<< sound stage"


# ── Noise ───────────────────────────────────────────────────────────────

class Noise:
    """Smooth value noise (cubic over a random lattice), summed in octaves."""

    def __init__(self, seed, size=256):
        rng = np.random.default_rng(seed)
        self.grids = [rng.uniform(-1, 1, (size, size)) for _ in range(6)]
        self.size = size

    def __call__(self, x, z, scale, octaves=4, gain=0.5):
        total = np.zeros_like(x, dtype=np.float64)
        amp, norm, freq = 1.0, 0.0, 1.0 / scale
        for o in range(octaves):
            g = self.grids[o % len(self.grids)]
            u = (x * freq) % self.size
            v = (z * freq) % self.size
            total += amp * map_coordinates(g, [u.ravel(), v.ravel()], order=3, mode="wrap").reshape(x.shape)
            norm += amp
            amp *= gain
            freq *= 2.03
        return total / norm


def smoothstep(e0, e1, x):
    t = np.clip((x - e0) / (e1 - e0), 0.0, 1.0)
    return t * t * (3 - 2 * t)


# ── Roads ───────────────────────────────────────────────────────────────

class Roads:
    """Every road sample of a track, with a flat lateral axis for banking."""

    def __init__(self, roads):
        P, R, Hw, B, self.samples = [], [], [], [], []
        for road in roads:
            s = tl.sample(tl.load_spline(os.path.join(ROOT, road["spline"])))
            self.samples.append(s)
            P.append(s.pos)
            R.append(s.right)
            Hw.append(np.full(len(s), road.get("half_width", 6.0)))
            # bridge spans: the ground there keeps its own shape (water, a
            # gully) instead of rising to the road; abutments ease in
            b = np.zeros(len(s))
            for t0, t1 in road.get("bridges", []):
                b[(s.t >= t0) & (s.t <= t1)] = 1.0
            if b.any():
                ramp = np.hanning(15)
                b = np.clip(np.convolve(np.r_[b[-7:], b, b[:7]], ramp / ramp.max() * 0.25, "same")[7:-7], 0, 1)
            B.append(b)
        self.P = np.vstack(P)
        self.R = np.vstack(R)
        self.half = np.concatenate(Hw)
        self.bridge = np.concatenate(B)
        flat = self.R[:, [0, 2]].copy()
        self.flat_len = np.maximum(np.linalg.norm(flat, axis=1), 1e-6)
        self.flat = flat / self.flat_len[:, None]
        self.tree = cKDTree(self.P[:, [0, 2]])
        self.main = self.samples[0]
        # where the road passes over itself (or another road): the two pass
        # within a road's width in plan, a storey apart
        pairs = self.tree.query_pairs(r=float(self.half.max()) * 2.0, output_type="ndarray")
        if len(pairs):
            dy = np.abs(self.P[pairs[:, 0], 1] - self.P[pairs[:, 1], 1])
            pairs = pairs[dy > 3.0]
        self.crossings = (self.P[pairs[:, 0]] + self.P[pairs[:, 1]]) * 0.5 if len(pairs) else np.zeros((0, 3))
        self.cross_tree = cKDTree(self.crossings[:, [0, 2]]) if len(self.crossings) else None

    def surface_at(self, idx, x, z, reach):
        """Road surface height at the lateral position of (x, z) beside sample
        `idx`, the bank carried out to `reach` metres and held level beyond."""
        dx = x - self.P[idx, 0]
        dz = z - self.P[idx, 2]
        s = dx * self.flat[idx, 0] + dz * self.flat[idx, 1]
        s = np.clip(s, -reach, reach)
        return self.P[idx, 1] + self.R[idx, 1] / self.flat_len[idx] * s

    def road_of(self, idx):
        """Which road (index into the recipe's roads) sample `idx` is on."""
        return int(np.searchsorted(np.cumsum([len(s) for s in self.samples]), idx, side="right"))

    def nearest(self, x, z):
        d, i = self.tree.query(np.c_[np.ravel(x), np.ravel(z)])
        return d.reshape(np.shape(x)), i.reshape(np.shape(x))


# ── Terrain ─────────────────────────────────────────────────────────────

class Terrain:
    def __init__(self, recipe, roads, seed):
        self.cfg = cfg = recipe["terrain"]
        self.roads = roads
        self.corr = recipe.get("corridor", 11.0)
        self.noise = Noise(seed)
        self.mode = cfg.get("mode", "meadow")
        lo = roads.P.min(axis=0)
        hi = roads.P.max(axis=0)
        m = cfg.get("margin", 260.0)
        self.x0, self.x1 = lo[0] - m, hi[0] + m
        self.z0, self.z1 = lo[2] - m, hi[2] + m
        extent = max(self.x1 - self.x0, self.z1 - self.z0)
        self.spacing = max(cfg.get("spacing", 3.0), extent / 260.0)
        self.nx = int(math.ceil((self.x1 - self.x0) / self.spacing)) + 1
        self.nz = int(math.ceil((self.z1 - self.z0) / self.spacing)) + 1
        self.x1 = self.x0 + (self.nx - 1) * self.spacing
        self.z1 = self.z0 + (self.nz - 1) * self.spacing
        xs = np.linspace(self.x0, self.x1, self.nx)
        zs = np.linspace(self.z0, self.z1, self.nz)
        self.X, self.Z = np.meshgrid(xs, zs)          # [z, x]
        self.H = self.height(self.X, self.Z)

    def natural(self, x, z, d):
        cfg = self.cfg
        P = self.roads.P
        # the land's own level: the road's heights, smoothed far and wide
        sigma = cfg.get("lift_sigma", 60.0)
        flat = np.c_[np.ravel(x), np.ravel(z)]
        lift = np.empty(len(flat))
        sub = P[:: max(1, len(P) // 300)]
        for a in range(0, len(flat), 20000):
            q = flat[a:a + 20000]
            d2 = ((q[:, None, 0] - sub[None, :, 0]) ** 2 + (q[:, None, 1] - sub[None, :, 2]) ** 2)
            w = np.exp(-d2 / (2 * sigma * sigma)) + 1e-300
            lift[a:a + 20000] = (w * sub[None, :, 1]).sum(1) / w.sum(1)
        lift = lift.reshape(np.shape(x)) * cfg.get("lift", 1.0)
        base = cfg.get("base", -0.6)
        away = smoothstep(self.corr, self.corr + 90.0, d)
        hills = cfg.get("hills", 5.0) * (0.5 + 0.5 * self.noise(x, z, cfg.get("hill_scale", 120.0), 4)) * away
        h = base + lift + hills
        # a massif: the broad mountain the road climbs, rising behind it. A
        # negative one is a hollow (a lagoon) and reaches right to the road,
        # where a bridge span lets the ground fall away beneath it
        for m in cfg.get("massif", []):
            mx, mz = m["center"]
            r2 = ((x - mx) ** 2 + (z - mz) ** 2) / (m["radius"] ** 2)
            h += m["height"] * np.exp(-r2) * (away if m["height"] > 0 else 1.0)
        # the far ring that closes the horizon
        ring = cfg.get("ring", 30.0)
        rs = cfg.get("ring_start", 160.0)
        rn = 0.55 + 0.45 * self.noise(x + 500, z - 300, cfg.get("ring_scale", 90.0), 4)
        if self.mode == "alpine":
            rn = rn ** 0.7 + 0.25 * np.abs(self.noise(x, z, 35.0, 3))
        h += ring * rn * smoothstep(rs, rs + 160.0, d)
        if self.mode == "coast":
            # the land drops to the sea on each open side: a shore line per sea,
            # `dir` pointing out to sea, `shore` its distance from the origin
            sea = np.zeros_like(h)
            for s in cfg.get("seas", [{"dir": [1.0, 0.0], "shore": 0.0}]):
                ax, az = s["dir"]
                along = (x * ax + z * az) / math.hypot(ax, az) - s["shore"]
                along += 14.0 * self.noise(x + 210, z, 70.0, 3)       # a ragged coast
                sea = np.maximum(sea, smoothstep(-20.0, 60.0, along))
            sea *= smoothstep(self.corr + 4.0, self.corr + 45.0, d)
            h = h * (1 - sea) + (cfg.get("sea_floor", -6.0) + 2.0 * self.noise(x, z, 40.0, 2)) * sea
        return h

    def height(self, x, z):
        roads = self.roads
        d, idx = roads.nearest(x, z)
        hug = roads.surface_at(idx, x, z, self.corr) - self.cfg.get("drop", 0.45)
        nat = self.natural(x, z, d)
        w = smoothstep(self.corr, self.corr + self.cfg.get("blend", 26.0), d)
        w = np.maximum(w, roads.bridge[idx])
        h = hug * (1 - w) + nat * w
        # never above any road's surface within its corridor (crossings, hairpins)
        dk, ik = roads.tree.query(np.c_[np.ravel(x), np.ravel(z)], k=min(96, len(roads.P)))
        xr = np.repeat(np.ravel(x)[:, None], dk.shape[1], 1)
        zr = np.repeat(np.ravel(z)[:, None], dk.shape[1], 1)
        cap = roads.surface_at(ik, xr, zr, self.corr) - self.cfg.get("drop", 0.45)
        reach = np.full(np.size(x), self.corr + 1.5)
        if roads.cross_tree is not None:
            # near a crossing the lower road keeps a wide cutting, so the upper
            # one stands as a bridge over it rather than on a wall of ground
            dc, _ = roads.cross_tree.query(np.c_[np.ravel(x), np.ravel(z)])
            reach += self.cfg.get("bridge_cut", 10.0) * smoothstep(40.0, 18.0, dc)
        cap = np.where(dk < reach[:, None], cap, np.inf).min(axis=1).reshape(np.shape(x))
        return np.minimum(h, cap)

    def sample(self, x, z):
        """Terrain height at arbitrary points, interpolated from the grid."""
        u = (np.asarray(x) - self.x0) / self.spacing
        v = (np.asarray(z) - self.z0) / self.spacing
        return map_coordinates(self.H, [np.ravel(v), np.ravel(u)], order=1, mode="nearest").reshape(np.shape(x))

    # ── painting ──
    def paint(self, size):
        cfg = self.cfg
        col = {k: np.array(v, dtype=np.float64) for k, v in cfg["colors"].items()}
        px = np.linspace(self.x0, self.x1, size)
        pz = np.linspace(self.z0, self.z1, size)
        X, Z = np.meshgrid(px, pz)
        H = self.sample(X, Z)
        gy, gx = np.gradient(H, pz[1] - pz[0], px[1] - px[0])
        slope = np.hypot(gx, gy)
        d, _ = self.roads.nearest(X, Z)
        n1 = self.noise(X, Z, 45.0, 4)
        n2 = self.noise(X + 77, Z - 31, 9.0, 3)
        n3 = self.noise(X - 5, Z + 9, 2.2, 2)
        t = smoothstep(-0.5, 0.6, n1)[..., None]
        img = col["grass"] * (1 - t) + col["grass_dark"] * t
        img *= (1.0 + 0.06 * n2 + 0.05 * n3)[..., None]
        if self.mode == "farm":
            img = self._fields(X, Z, d, img, col)
        if cfg.get("lawn", 0.0) > 0:
            lawn = smoothstep(cfg["lawn"] + 10, cfg["lawn"], d)[..., None]
            stripe = (np.floor((X * 0.8 + Z * 0.6) / 5.0) % 2)[..., None]
            img = img * (1 - lawn) + (col["lawn"] * (0.93 + 0.1 * stripe) * (1 + 0.03 * n3[..., None])) * lawn
        rock = smoothstep(cfg.get("rock_slope", 0.75), cfg.get("rock_slope", 0.75) + 0.35, slope + 0.15 * n2)[..., None]
        img = img * (1 - rock) + col["rock"] * (1 + 0.08 * n2[..., None]) * rock
        if "snow_line" in cfg:
            sn = smoothstep(cfg["snow_line"], cfg["snow_line"] + 12, H + 8 * n1)
            sn *= 1 - 0.6 * smoothstep(1.1, 1.6, slope)
            img = img * (1 - sn[..., None]) + col["snow"] * sn[..., None]
        if self.mode == "coast":
            sea = cfg.get("sea_level", 0.0)
            sand = smoothstep(sea + 2.6, sea + 1.2, H + 0.6 * n2)[..., None]
            img = img * (1 - sand) + col["sand"] * (1 + 0.04 * n3[..., None]) * sand
            wet = smoothstep(sea + 0.2, sea - 1.0, H)[..., None]
            img = img * (1 - wet) + col["seabed"] * wet
        # contact shade along the verge so the road sits in the ground
        shade = 1.0 - 0.22 * smoothstep(self.corr + 4.0, self.corr - 1.0, d)
        img *= shade[..., None]
        img = np.clip(img, 0, 1)
        # JPEG inside the GLB: a painted ground has no hard edges to ring, and
        # it is a sixth the size of a PNG (the web build downloads all four)
        buf = io.BytesIO()
        Image.fromarray((img * 255 + 0.5).astype(np.uint8), "RGB").save(buf, "JPEG", quality=88)
        buf.seek(0)
        return Image.open(buf)

    def _fields(self, X, Z, d, img, col):
        """Harvest patchwork: rotated plots of wheat, stubble, plough and pasture."""
        a = math.radians(self.cfg.get("field_angle", 18.0))
        u = X * math.cos(a) + Z * math.sin(a) + 9 * self.noise(X, Z, 60.0, 2)
        v = -X * math.sin(a) + Z * math.cos(a) + 9 * self.noise(X + 40, Z, 60.0, 2)
        fu, fv = np.floor(u / 46.0), np.floor(v / 30.0)
        hsh = (np.sin(fu * 12.9898 + fv * 78.233) * 43758.5453) % 1.0
        fields = [col[k] for k in self.cfg.get("fields", ["wheat", "grass", "plough", "grass_dark", "stubble"])]
        out = img.copy()
        for k, c in enumerate(fields):
            m = (np.floor(hsh * len(fields)) == k)
            tex = c * (1 + 0.05 * self.noise(X, Z, 3.0, 2))[..., None]
            if k % 2 == 0:  # crop rows
                rows = (np.floor(v / 1.6) % 2)[..., None]
                tex = tex * (0.92 + 0.12 * rows)
            out = np.where(m[..., None], tex, out)
        # hedgerows between the plots
        edge = np.minimum(np.abs((u / 46.0) % 1.0 - 0.5), np.abs((v / 30.0) % 1.0 - 0.5))
        hedge = smoothstep(0.47, 0.5, edge)[..., None]
        out = out * (1 - hedge) + col["grass_dark"] * 0.8 * hedge
        keep = smoothstep(self.corr + 30, self.corr + 55, d)[..., None]
        return img * (1 - keep) + out * keep

    LOD_STEPS = (1, 2, 4)      # grid points kept per level: every one, every 2nd, every 4th
    SKIRT = 2.5                # metres a tile's edge hangs down, to hide cracks between levels

    def mesh(self, texture, lod):
        """The ground as tiles, each at three levels of detail (#56). A tile's
        levels measure to its full level's bounds, so the camera's own tile
        and its neighbours stay full. Coarser levels skip grid points; where
        two levels meet, a skirt hanging from each tile's inner edges fills
        the crack. Normals come from the full grid, so a level shades like
        the full one, and in the road corridor a coarse level takes the
        lowest ground round each point so it never pokes through the road."""
        import trimesh
        from scipy.ndimage import minimum_filter
        from trimesh.visual.material import PBRMaterial
        nx, nz = self.nx, self.nz
        H = self.H
        gz, gx = np.gradient(H, self.spacing)
        N = np.dstack([-gx, np.ones_like(H), -gz])
        N /= np.linalg.norm(N, axis=2, keepdims=True)
        d, _ = self.roads.nearest(self.X, self.Z)
        corridor = d < self.corr + 4.0
        heights = {s: H if s == 1 else np.where(corridor, minimum_filter(H, size=2 * s + 1, mode="nearest"), H)
                   for s in self.LOD_STEPS}
        U = (self.X - self.x0) / (self.x1 - self.x0)
        Vt = 1.0 - (self.Z - self.z0) / (self.z1 - self.z0)
        mat = PBRMaterial(name="ground", baseColorTexture=texture, metallicFactor=0.0, roughnessFactor=0.95)
        bands = [(0.0, lod["terrain_near"]), (lod["terrain_near"], lod["terrain_far"]), (lod["terrain_far"], None)]

        def cuts(n):
            tiles = max(1, int(math.ceil((n - 1) / lod["terrain_tile"])))
            return np.linspace(0, n - 1, tiles + 1).round().astype(int)

        scene = trimesh.Scene()
        xs, zs = cuts(nx), cuts(nz)
        for tj in range(len(zs) - 1):
            for ti in range(len(xs) - 1):
                i0, i1, j0, j1 = xs[ti], xs[ti + 1], zs[tj], zs[tj + 1]
                block = H[j0:j1 + 1, i0:i1 + 1]
                ref = ([self.X[0, i0], float(block.min()), self.Z[j0, 0]],
                       [self.X[0, i1], float(block.max()), self.Z[j1, 0]])
                # an edge on the world's rim has no neighbour to crack against
                inner = {"x0": ti > 0, "x1": ti < len(xs) - 2, "z0": tj > 0, "z1": tj < len(zs) - 2}
                for level, (step, (near, far)) in enumerate(zip(self.LOD_STEPS, bands)):
                    ii = np.r_[np.arange(i0, i1, step), i1]
                    jj = np.r_[np.arange(j0, j1, step), j1]
                    m = self._tile(ii, jj, heights[step], N, U, Vt, inner)
                    m.visual = trimesh.visual.TextureVisuals(uv=m.metadata.pop("uv"), material=mat)
                    m.metadata = gp.lod_extras(near, far, ref)
                    scene.add_geometry(m, geom_name=f"ground_{ti}_{tj}_l{level}")
        return scene

    def _tile(self, ii, jj, Hs, N, U, Vt, inner):
        """One tile at one level: the grid points (jj x ii), two triangles a
        cell, and a skirt down from each inner edge (both faces, since the
        crack it fills can be seen from either side)."""
        import trimesh
        J, I = np.meshgrid(jj, ii, indexing="ij")
        nxl, nzl = len(ii), len(jj)
        V = [np.c_[self.X[J, I].ravel(), Hs[J, I].ravel(), self.Z[J, I].ravel()]]
        NN = [N[J, I].reshape(-1, 3)]
        UV = [np.c_[U[J, I].ravel(), Vt[J, I].ravel()]]
        ci, cj = np.meshgrid(np.arange(nxl - 1), np.arange(nzl - 1))
        a = (cj * nxl + ci).ravel()
        b, c = a + nxl, a + 1          # +z, +x
        F = [np.c_[a, b, c], np.c_[c, b, b + 1]]
        grid = np.arange(nxl * nzl).reshape(nzl, nxl)
        edges = {"z0": grid[0, :], "z1": grid[-1, :], "x0": grid[:, 0], "x1": grid[:, -1]}
        base = nxl * nzl
        for side, ring in edges.items():
            if not inner[side]:
                continue
            top = V[0][ring]
            V.append(top - [0.0, self.SKIRT, 0.0])
            NN.append(NN[0][ring])
            UV.append(UV[0][ring])
            low = base + np.arange(len(ring))
            p, q, pl, ql = ring[:-1], ring[1:], low[:-1], low[1:]
            F += [np.c_[p, q, ql], np.c_[p, ql, pl], np.c_[p, ql, q], np.c_[p, pl, ql]]
            base += len(ring)
        m = trimesh.Trimesh(vertices=np.vstack(V), faces=np.vstack(F), vertex_normals=np.vstack(NN), process=False)
        m.metadata["uv"] = np.vstack(UV)
        return m


# ── Placement ───────────────────────────────────────────────────────────

def yaw_facing(dx, dz):
    """Engine yaw (deg) turning a prop's +Z toward (dx, dz)."""
    return math.degrees(math.atan2(dx, dz))


class Dresser:
    def __init__(self, recipe_path):
        with open(recipe_path, "rb") as f:
            self.recipe = r = tomllib.load(f)
        self.name = os.path.basename(recipe_path).replace(".dress.toml", "")
        self.seed = r.get("seed", 11)
        self.rng = np.random.default_rng(self.seed)
        self.roads = Roads(r["roads"])
        print(f"  roads: {len(self.roads.P)} samples")
        self.terrain = Terrain(r, self.roads, self.seed)
        print(f"  terrain: {self.terrain.nx}x{self.terrain.nz} at {self.terrain.spacing:.1f} m")
        self.placed = []        # (prop Prop, world xform)
        self.footprints = []    # (x, z, r)
        self.entities = []      # TOML blocks
        self.standalone = []    # (prop, world xform) of the entities, for the camera stage
        self.lights = []

    # where things go
    def along(self, t, side, offset, on_road=False, spline=0):
        s = self.roads.samples[spline]
        i = s.at(t)
        pos, fwd, _, _ = s.frame(t)
        fl = np.array([fwd[0], 0.0, fwd[2]])
        fl /= max(np.linalg.norm(fl), 1e-9)
        right = np.array([-fl[2], 0.0, fl[0]])     # forward x up, flattened
        p = pos + right * side * offset
        if on_road:
            y = pos[1]
        else:
            y = float(self.terrain.sample(np.array([p[0]]), np.array([p[2]]))[0])
        return np.array([p[0], y, p[2]]), fl, right, i

    def free(self, x, z, r):
        for fx, fz, fr in self.footprints:
            if (fx - x) ** 2 + (fz - z) ** 2 < (fr + r) ** 2:
                return False
        return True

    def put(self, prop, x, y, z, yaw, scale=1.0, foot=0.0, sink=0.15):
        """Place a gp.Lodded prop (every detail level from one seed)."""
        xf = gp.chain(gp.T(x, y - sink * scale, z), gp.Ry(yaw), gp.S(scale))
        self.placed.append((prop, xf))
        if foot > 0:
            self.footprints.append((x, z, foot))

    def run_place(self):
        for spec in self.recipe.get("place", []):
            prop = gp.lodded(spec["prop"], spec.get("seed", 0))
            lo, hi = prop.at(0).bounds()
            foot = spec.get("foot", 0.5 * max(hi[0] - lo[0], hi[2] - lo[2]))
            count = spec.get("count", 1)
            for k in range(count):
                t = spec["t"] + k * spec.get("step_t", 0.0)
                side = spec.get("side", 1)
                pos, fwd, right, _ = self.along(t, side, spec.get("offset", 16.0), side == 0, spec.get("spline", 0))
                if "y" in spec:
                    pos[1] = spec["y"]
                if side == 0:
                    yaw = yaw_facing(fwd[0], fwd[2])
                else:
                    to_road = -right * side
                    yaw = yaw_facing(to_road[0], to_road[2])
                yaw += spec.get("yaw", 0.0)
                self.put(prop, pos[0], pos[1] + spec.get("lift", 0.0), pos[2], yaw, spec.get("scale", 1.0), foot,
                         sink=spec.get("sink", 0.15))

    def run_runs(self):
        for spec in self.recipe.get("run", []):
            s = self.roads.samples[spec.get("spline", 0)]
            length = self._arc(s, spec["t0"], spec["t1"])
            every = spec["every"]
            n = max(1, int(length / every))
            sides = spec.get("sides", [spec.get("side", 0)])
            for k in range(n + 1):
                t = spec["t0"] + (spec["t1"] - spec["t0"]) * k / n
                for j, side in enumerate(sides):
                    if spec.get("alternate") and (k + j) % 2:
                        continue
                    prop = gp.lodded(spec["prop"], spec.get("seed", k))
                    pos, fwd, right, _ = self.along(t, side, spec.get("offset", 0.0), side == 0 or spec.get("on_road", False),
                                                    spec.get("spline", 0))
                    # A roadside prop within `clear` metres of another road's
                    # centre (on a branch, or in the gore between two roads'
                    # verges) is left out; its own road's hairpins don't count
                    if side != 0:
                        clear = spec.get("clear", spec.get("offset", 0.0) + 2.0)
                        near = self.roads.tree.query_ball_point([pos[0], pos[2]], clear)
                        if any(self.roads.road_of(i) != spec.get("spline", 0) for i in near):
                            continue
                    if side == 0 or spec.get("parallel", False):
                        yaw = yaw_facing(fwd[0], fwd[2]) + spec.get("yaw", 0.0)
                    else:
                        to_road = -right * side
                        yaw = yaw_facing(to_road[0], to_road[2]) + spec.get("yaw", 0.0)
                    self.put(prop, pos[0], pos[1] + spec.get("lift", 0.0), pos[2], yaw, spec.get("scale", 1.0),
                             spec.get("foot", 0.0), sink=spec.get("sink", 0.0 if side == 0 else 0.1))
                    if "light" in spec and len(self.lights) < 16 and (k % spec["light"].get("every", 1) == 0):
                        lo = spec["light"]
                        off = np.array(lo.get("at", [0.9, 3.95, 0.0]))
                        w = gp.chain(gp.T(*pos), gp.Ry(yaw)) @ np.r_[off, 1.0]
                        self.lights.append((w[:3], lo))

    @staticmethod
    def _arc(s, t0, t1):
        i0, i1 = s.at(t0), s.at(t1)
        if i1 < i0:
            idx = list(range(i0, len(s))) + list(range(0, i1 + 1))
        else:
            idx = list(range(i0, i1 + 1))
        p = s.pos[idx]
        return float(np.linalg.norm(np.diff(p, axis=0), axis=1).sum())

    def run_scatter(self):
        T = self.terrain
        for spec in self.recipe.get("scatter", []):
            want = spec["count"]
            near, far = spec.get("near", 16.0), spec.get("far", 140.0)
            variants = [gp.lodded(spec["prop"], v) for v in range(spec.get("variants", 3))]
            radius = spec.get("radius", 2.0)
            got, tries = 0, 0
            centres = []
            clump = spec.get("clump", 0.0)
            while got < want and tries < want * 60:
                tries += 1
                if centres and self.rng.random() < clump:
                    cx, cz = centres[self.rng.integers(len(centres))]
                    x = cx + self.rng.normal(0, spec.get("clump_size", 12.0))
                    z = cz + self.rng.normal(0, spec.get("clump_size", 12.0))
                else:
                    x = self.rng.uniform(T.x0 + 20, T.x1 - 20)
                    z = self.rng.uniform(T.z0 + 20, T.z1 - 20)
                d, _ = self.roads.nearest(np.array([x]), np.array([z]))
                d = float(d[0])
                if d < near or d > far:
                    continue
                # thin out with distance so the near field reads and the far field fills
                if self.rng.random() > 1.0 - spec.get("falloff", 0.6) * (d - near) / max(far - near, 1):
                    continue
                y = float(T.sample(np.array([x]), np.array([z]))[0])
                if y < spec.get("min_h", -1e9) or y > spec.get("max_h", 1e9):
                    continue
                if not self.free(x, z, radius):
                    continue
                s = self.rng.uniform(*spec.get("scale", [0.85, 1.25]))
                self.put(variants[self.rng.integers(len(variants))], x, y, z,
                         self.rng.uniform(0, 360), s, radius * s, sink=spec.get("sink", 0.2))
                centres.append((x, z))
                got += 1
            print(f"  scatter {spec['prop']}: {got}/{want}")

    def run_entities(self):
        for k, spec in enumerate(self.recipe.get("entity", [])):
            side = spec.get("side", 1)
            pos, fwd, right, _ = self.along(spec["t"], side, spec.get("offset", 14.0), side == 0, spec.get("spline", 0))
            if "y" in spec:
                pos[1] = spec["y"]
            if side == 0:
                yaw = yaw_facing(fwd[0], fwd[2])
            else:
                to_road = -right * side
                yaw = yaw_facing(to_road[0], to_road[2])
            yaw += spec.get("yaw", 0.0)
            name = spec.get("name", f"dress_{spec['asset'].replace('prop_', '')}_{k}")
            pos[1] += spec.get("lift", 0.0) - spec.get("sink", 0.1)
            self.entities.append(entity_block(name, spec["asset"], pos, yaw, spec.get("scale", 1.0)))
            if spec["asset"] in gp.STANDALONE:
                prop = gp.STANDALONE[spec["asset"]]()[0]
                self.standalone.append((prop, gp.chain(gp.T(*pos), gp.Ry(yaw), gp.S(spec.get("scale", 1.0)))))
            self.footprints.append((pos[0], pos[2], spec.get("foot", 5.0)))

    def run_pillars(self):
        """Columns under any road standing well clear of the ground, kept off
        whatever road runs beneath."""
        spec = self.recipe.get("pillars")
        if not spec:
            return
        roads = self.roads
        every = spec.get("every", 12.0)
        n = 0
        for s, road in zip(roads.samples, self.recipe["roads"]):
            half = road.get("half_width", 6.0)
            step = max(1, int(round(every / max(np.linalg.norm(s.pos[1] - s.pos[0]), 0.1))))
            for i in range(0, len(s), step):
                p, f = s.pos[i], s.fwd[i]
                fl = np.array([f[0], 0.0, f[2]]) / max(np.hypot(f[0], f[2]), 1e-9)
                right = np.array([-fl[2], 0.0, fl[0]])
                for side in (-1, 1):
                    q = p + right * side * (half - 1.2)
                    g = float(self.terrain.sample(np.array([q[0]]), np.array([q[2]]))[0])
                    top = p[1] + s.right[i][1] / max(np.hypot(s.right[i][0], s.right[i][2]), 1e-6) * side * (half - 1.2) - 0.3
                    if top - g < spec.get("min_gap", 2.5):
                        continue
                    near = roads.tree.query_ball_point([q[0], q[2]], half + 2.0)
                    if any(roads.P[j, 1] < top - 2.0 for j in near):
                        continue
                    self.put(gp.Lodded(lambda h=top - g + 0.6: gp.pillar(h)), q[0], g - 0.6, q[2],
                             yaw_facing(fl[0], fl[2]), sink=0.0)
                    n += 1
        print(f"  pillars: {n}")

    def build(self):
        self.run_entities()
        self.run_place()
        self.run_runs()
        self.run_pillars()
        self.run_scatter()

    def camera_stage(self):
        """The race camera's view of the start/finish line: a box round each
        prop near it that could stand between the camera and a kart, and the
        ground's heights, since none of the dressing collides."""
        spec = self.recipe.get("camera_stage", {})
        reach = spec.get("reach", 110.0)
        step = spec.get("step", 3.5)
        c = self.roads.samples[0].frame(0.0)[0]
        boxes = []
        for prop, xf in self.placed + self.standalone:
            if math.hypot(xf[0, 3] - c[0], xf[2, 3] - c[2]) > reach + 20.0:
                continue
            if isinstance(prop, gp.Lodded):
                prop = prop.at(0)
            scale = float(np.linalg.norm(xf[:3, 0]))
            cos, sin = xf[0, 0] / scale, xf[0, 2] / scale
            for lo, hi in prop.blockers():
                mid = xf @ np.r_[(lo + hi) / 2, 1.0]
                half = (hi - lo) / 2 * scale
                boxes += [*mid[:3], *half, cos, sin]
        # Bridge decks: the road and its grass verges where they stand clear
        # of the ground. The road collides but the verges don't, and from
        # above a verge hides whatever is under the bridge
        for s, road in zip(self.roads.samples, self.recipe["roads"]):
            half_w = road.get("half_width", 6.0) + 5.0
            every = max(1, int(round(4.0 / max(np.linalg.norm(s.pos[1] - s.pos[0]), 0.1))))
            for i in range(0, len(s), every):
                p, f = s.pos[i], s.fwd[i]
                if math.hypot(p[0] - c[0], p[2] - c[2]) > reach + 10.0:
                    continue
                if p[1] - float(self.terrain.sample(np.array([p[0]]), np.array([p[2]]))[0]) < 2.5:
                    continue
                fl = math.hypot(f[0], f[2])
                seg = float(np.linalg.norm(s.pos[min(i + every, len(s) - 1)] - p))
                # local +Z along the road: yaw turns +Z to the forward direction
                boxes += [p[0], p[1] - 0.25, p[2], half_w, 0.35, seg / 2 + 0.3, f[2] / fl, f[0] / fl]
        n = int(math.ceil(2 * reach / step)) + 1
        x0, z0 = c[0] - reach, c[2] - reach
        gx, gz = np.meshgrid(x0 + np.arange(n) * step, z0 + np.arange(n) * step)   # [z, x]
        ground = self.terrain.sample(gx, gz)
        print(f"  camera stage: {len(boxes) // 8} boxes, {n}x{n} ground")
        f2 = lambda v: f"{v:.2f}"      # always a decimal point: TOML floats, not integers
        return "\n".join([
            "[entities.dress_camera_stage]",
            "[entities.dress_camera_stage.camera_stage]",
            f"ground_x0 = {f2(x0)}", f"ground_z0 = {f2(z0)}", f"ground_step = {f2(step)}",
            f"ground_nx = {n}", f"ground_nz = {n}",
            "boxes = [" + ", ".join(f2(v) for v in boxes) + "]",
            "ground = [" + ", ".join(f2(v) for v in ground.ravel()) + "]",
            ""])

    def lod_config(self):
        """The recipe's `[lod]` table over the defaults. Distances are metres
        from the camera to the nearest point of a region (or terrain tile),
        so every prop in it is at least that far: nothing near the road
        changes level. Props shorter than `keep_height` are left out of the
        last level (a pumpkin at 160 m is a few pixels)."""
        cfg = {"near": 70.0, "far": 160.0, "keep_height": 2.2,
               "terrain_tile": 64, "terrain_near": 90.0, "terrain_far": 200.0}
        cfg.update(self.recipe.get("lod", {}))
        return cfg

    def region_levels(self, placed, lod):
        """[(Prop, extras)] for one region: everything at full detail near,
        everything simplified in the middle distance, the tall things
        simplified far. All three measure to the full level's bounds."""
        full, mid, far = gp.Prop(), gp.Prop(), gp.Prop()
        for prop, xf in placed:
            full.extend(prop.at(0), xf)
            mid.extend(prop.at(1), xf)
            lo, hi = prop.at(0).bounds()
            if (hi[1] - lo[1]) * float(np.linalg.norm(xf[:3, 1])) >= lod["keep_height"]:
                far.extend(prop.at(2), xf)
        ref = full.bounds()
        levels = [(full, gp.lod_extras(0.0, lod["near"], ref)),
                  (mid, gp.lod_extras(lod["near"], lod["far"], ref)),
                  (far, gp.lod_extras(lod["far"], None, ref))]
        return [(p, e) for p, e in levels if p.parts] or levels[:1]

    def write(self):
        models = os.path.join(ROOT, "models")
        for f in os.listdir(models):
            if re.fullmatch(rf"dress_{self.name}_(\d+|terrain)\.glb", f):
                os.remove(os.path.join(models, f))
        lod = self.lod_config()
        tex = self.terrain.paint(self.recipe["terrain"].get("texture_size", 2048))
        n, tri_levels = gp.write_glb_scene_single(self.terrain.mesh(tex, lod),
                                                  os.path.join(models, f"dress_{self.name}_terrain.glb"))
        print(f"  terrain glb: {n / 1e6:.1f} MB, triangles by level {tri_levels}")
        blocks = [entity_block(f"dress_terrain", f"dress_{self.name}_terrain", [0, 0, 0], 0.0)]
        # merge by region; each region holds its levels of detail
        size = self.recipe.get("chunk", 180.0)
        cells = {}
        for prop, xf in self.placed:
            key = (int(math.floor(xf[0, 3] / size)), int(math.floor(xf[2, 3] / size)))
            cells.setdefault(key, []).append((prop, xf))
        tris = [0, 0, 0]
        for k, key in enumerate(sorted(cells)):
            levels = self.region_levels(cells[key], lod)
            for i, (chunk, _) in enumerate(levels):
                tris[i] += chunk.triangles()
            asset = f"dress_{self.name}_{k}"
            gp.write_lod_glb(levels, os.path.join(models, asset + ".glb"))
            blocks.append(entity_block(f"dress_chunk_{k}", asset, [0, 0, 0], 0.0))
        print(f"  {len(self.placed)} props in {len(cells)} chunks, triangles by level {tris}")
        blocks += self.entities
        blocks.append(self.camera_stage())
        for k, (p, lo) in enumerate(self.lights):
            blocks.append(light_block(f"dress_light_{k:02d}", p, lo))
        recipe_rel = f"tracks/{self.name}.dress.toml"
        text = "\n".join([
            f"{BEGIN}: generated by tools/dress_track.py from {recipe_rel}.",
            "# Edit the recipe and rerun; hand edits here are replaced. Nothing",
            "# here collides: the road and walls are the only physics.",
            "",
            *blocks,
            END,
        ])
        splice(self.recipe["scene"], BEGIN, END, text, "SET DRESSING — terrain, scenery, landmarks, lamps")
        print(f"  wrote {len(blocks)} entities into {self.recipe['scene']}")
        write_sound_stage(self.recipe, self.roads, self.name)


def splice(scene, begin, end, text, banner):
    """Put `text` (which opens with `begin` and closes with `end`) in place of
    the scene's block between those markers, or at its end under `banner`."""
    scene_path = os.path.join(ROOT, scene)
    src = open(scene_path, encoding="utf-8").read()
    if begin in src:
        a = src.index(begin)
        b = src.index(end, a) + len(end)
        src = src[:a] + text + src[b:]
    else:
        src = src.rstrip("\n") + "\n\n\n# ============================================================\n" \
              f"#  {banner}\n" \
              "# ============================================================\n\n" + text + "\n"
    open(scene_path, "w", encoding="utf-8", newline="\n").write(src)


# ── The sound stage (#82) ───────────────────────────────────────────────

# What the recipe's `[sound]` table can change. The crowd carries far and
# thin (a rolloff under 1: -60 * r^rolloff dB at r of the way from
# min_distance to max_distance), so it swells along the stands and is still
# faintly there round the back. min_distance defaults to the stands' own
# reach: the farthest point of the group from the road beside its middle,
# plus `crowd_margin`, so the whole stand is heard at full. A grandstand
# `[[place]]` can say `crowd = false`, `crowd_volume` or `crowd_min`; a
# `[[run]]` says `room = false` or `room = <mix>`.
SOUND_DEFAULTS = {
    "crowd_volume": 0.26,      # at the stands, about 3 dB over the old everywhere-crowd (0.15)
    "crowd_max": 500.0,
    "crowd_rolloff": 0.75,
    "crowd_margin": 4.0,
    "crowd_lift": 4.0,         # metres over the road: the middle of the seats
    "room_mix": 0.35,          # the world bus's reverb inside a tunnel
}


def sound_stage(recipe, roads):
    """The scene's sound-stage block: a crowd per group of grandstands and a
    room per tunnel, both from the recipe, so moving either moves its sound."""
    cfg = dict(SOUND_DEFAULTS)
    cfg.update(recipe.get("sound", {}))
    main = roads.samples[0]
    f2 = lambda v: f"{v:.3f}"
    lines = []
    crowds = []
    for spec in recipe.get("place", []):
        if spec["prop"] != "grandstand" or spec.get("crowd") is False:
            continue
        s = roads.samples[spec.get("spline", 0)]
        n = spec.get("count", 1)
        mid = spec["t"] + (n - 1) / 2 * spec.get("step_t", 0.0)
        pos, fwd, _, _ = s.frame(mid)
        fl = np.array([fwd[0], 0.0, fwd[2]])
        fl /= max(np.linalg.norm(fl), 1e-9)
        right = np.array([-fl[2], 0.0, fl[0]])
        side, offset = spec.get("side", 1), spec.get("offset", 16.0)
        p = pos + right * side * offset
        # half the group's length along the road, out to its last stand's end
        lo, hi = gp.lodded("grandstand", spec.get("seed", 0)).at(0).bounds()
        last = spec["t"] + (n - 1) * spec.get("step_t", 0.0)
        half = Dresser._arc(s, spec["t"], last) / 2 + 0.5 * max(hi[0] - lo[0], hi[2] - lo[2])
        near = spec.get("crowd_min", math.hypot(half, offset) + cfg["crowd_margin"])
        k = len(crowds)
        crowds.append((p, near))
        lines += [
            f"[entities.dress_crowd_{k}]",
            f"[entities.dress_crowd_{k}.transform]",
            f"position = [{fmt(p[0])}, {fmt(pos[1] + cfg['crowd_lift'])}, {fmt(p[2])}]",
            f"[entities.dress_crowd_{k}.audio_source]",
            'file = "audio/crowd_ambient.ogg"',
            'bus = "world"',
            "spatial = true",
            "loop = true",
            "autoplay = true",
            f"volume = {f2(spec.get('crowd_volume', cfg['crowd_volume']))}",
            f"min_distance = {f2(near)}",
            f"max_distance = {f2(cfg['crowd_max'])}",
            f"rolloff = {f2(cfg['crowd_rolloff'])}",
            "",
        ]
    rooms = []
    for spec in recipe.get("run", []):
        room = spec.get("room", spec["prop"].startswith("tunnel_"))
        if room is False or spec.get("spline", 0) != 0:
            continue
        mix = cfg["room_mix"] if room is True else float(room)
        # t isn't distance (each control point's segment is an equal share
        # of it), so the room carries its own metres per t
        per_t = Dresser._arc(main, spec["t0"], spec["t1"]) / max((spec["t1"] - spec["t0"]) % 1.0, 1e-6)
        rooms += [spec["t0"], spec["t1"], mix, per_t]
    lines = [
        "[entities.dress_sound_stage]",
        "[entities.dress_sound_stage.sound_stage]",
        "rooms = [" + ", ".join(f2(v) for v in rooms) + "]",
        "",
    ] + lines
    print(f"  sound stage: {len(crowds)} crowds (min_distance "
          + ", ".join(f"{near:.0f} m" for _, near in crowds) + f"), {len(rooms) // 4} rooms ("
          + ", ".join(f"{rooms[i + 3] * ((rooms[i + 1] - rooms[i]) % 1.0):.0f} m" for i in range(0, len(rooms), 4)) + ")")
    return lines


def write_sound_stage(recipe, roads, name):
    text = "\n".join([
        f"{SOUND_BEGIN}: generated by tools/dress_track.py from tracks/{name}.dress.toml.",
        "# Where the track sounds like a place: the crowd at the stands, and",
        "# the tunnels' room (sfx.rhai). Edit the recipe's [[place]] and [[run]]",
        "# or [sound], and rerun (--sound writes only this block).",
        "",
        *sound_stage(recipe, roads),
        SOUND_END,
    ])
    splice(recipe["scene"], SOUND_BEGIN, SOUND_END, text, "SOUND STAGE — the crowd at the stands, the tunnels' room")


def fmt(v):
    return f"{v:.3f}".rstrip("0").rstrip(".") if abs(v) > 1e-9 else "0"


def entity_block(name, asset, pos, yaw, scale=1.0):
    lines = [f"[entities.{name}]", f"[entities.{name}.transform]",
             f"position = [{fmt(pos[0])}, {fmt(pos[1])}, {fmt(pos[2])}]"]
    if abs(yaw) > 1e-6:
        lines.append(f"rotation = [0, {fmt(yaw)}, 0]")
    if abs(scale - 1.0) > 1e-6:
        lines.append(f"scale = [{fmt(scale)}, {fmt(scale)}, {fmt(scale)}]")
    lines += [f"[entities.{name}.model]", f'asset = "{asset}"', ""]
    return "\n".join(lines)


def light_block(name, p, lo):
    c = lo.get("color", [1.0, 0.8, 0.5])
    return "\n".join([
        f"[entities.{name}]", f"[entities.{name}.transform]",
        f"position = [{fmt(p[0])}, {fmt(p[1])}, {fmt(p[2])}]",
        f"[entities.{name}.light]", 'type = "point"',
        f"color = [{fmt(c[0])}, {fmt(c[1])}, {fmt(c[2])}]",
        f"intensity = {fmt(lo.get('intensity', 3.0))}",
        f"range = {fmt(lo.get('range', 14.0))}", ""])


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)
    sound_only = "--sound" in sys.argv
    for path in sys.argv[1:]:
        if path.startswith("--"):
            continue
        if sound_only:
            print(f"Sound stage for {path}")
            with open(path, "rb") as f:
                recipe = tomllib.load(f)
            write_sound_stage(recipe, Roads(recipe["roads"]),
                              os.path.basename(path).replace(".dress.toml", ""))
            continue
        print(f"Dressing {path}")
        d = Dresser(path)
        d.build()
        d.write()


if __name__ == "__main__":
    main()
