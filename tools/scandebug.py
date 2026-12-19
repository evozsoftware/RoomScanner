#!/usr/bin/env python3
"""Look into a Room Scanner debug package (Export > Make debug package) on a PC.

Needs Python 3.9+ and Pillow. Commands:

  info     PACKAGE              build, settings, notes, timings, alignment (to the mesh, and of the photos
                                to each other), fusion, photos, warnings
  render   PACKAGE [options]    images of the model: dollhouse (iso1-4), plan, walls from inside (wall1-4);
                                --mode back marks inside-out faces (no camera in front of them) in red
  photo    PACKAGE ID [ID ...]  one keyframe: its photo, the model seen from its camera, both blended,
                                its depth map, and where the texture uses it
  path     PACKAGE              plan with the camera path and where every photo was taken
  missing  PACKAGE [options]    surface that ARKit's mesh or the keyframe depth maps saw but the model
                                lacks (thin legs, missed furniture), the model's holes (open-edge loops),
                                and images that mark them (cyan ARKit, red depth, yellow holes)
  poses    PACKAGE [options]    tracking quality: how far each photo's depth lies from ARKit's mesh at
                                its raw pose and after alignment, over time
  selftest                      builds a synthetic package and runs every command on it

PACKAGE is the debug zip or its unzipped folder. Images go to debug/out/<package name>/.
The renderer is pure Python (z-sorted triangles drawn with Pillow, then textured per pixel), so a
view of a few hundred thousand triangles takes several seconds.
"""

import argparse
import colorsys
import contextlib
import io
import json
import math
import os
import struct
import sys
import time
import zipfile
import zlib
from array import array

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:  # pragma: no cover
    sys.exit("This tool needs Pillow: python -m pip install pillow")

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
OUT_ROOT = os.path.join(REPO, "debug", "out")

SURFACES = ["Other", "Wall", "Floor", "Ceiling", "Table", "Seat", "Window", "Door"]
SURFACE_COLORS = [(150, 150, 150), (120, 170, 230), (190, 140, 90), (240, 220, 120),
                  (240, 150, 60), (170, 110, 220), (90, 210, 220), (110, 200, 110)]
CEILING = 3
MISSING = (255, 0, 255)  # nothing there: holes and background
NEAR = 0.05
ARCHIVE_MAGIC = 0x31435352
MODES = ["texture", "plain", "photo", "surface", "patches", "arkit", "back"]
BACK_COLOR = (230, 40, 40)  # inside-out faces in render --mode back

for _name, _code in (("f", "f"), ("I", "I"), ("i", "i"), ("H", "H")):
    assert array(_code).itemsize == struct.calcsize(_code), "unexpected C type size"


# --------------------------------------------------------------------------------------------------
# Small vector helpers (tuples)

def sub(a, b):
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def add(a, b):
    return (a[0] + b[0], a[1] + b[1], a[2] + b[2])


def scale(a, s):
    return (a[0] * s, a[1] * s, a[2] * s)


def dot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def cross(a, b):
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def length(a):
    return math.sqrt(dot(a, a))


def normalize(a):
    n = length(a)
    return (a[0] / n, a[1] / n, a[2] / n) if n > 1e-12 else (0.0, 0.0, 0.0)


def num(value, default=float("nan")):
    """JSON numbers; the app writes NaN and infinity as strings."""
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def percentile(values, p):
    if not values:
        return float("nan")
    ordered = sorted(values)
    k = min(len(ordered) - 1, max(0, int(round(p / 100 * (len(ordered) - 1)))))
    return ordered[k]


# --------------------------------------------------------------------------------------------------
# Package files

class Mesh:
    """A triangle mesh as flat arrays (positions/normals xyz, uvs uv, indices abc)."""

    def __init__(self):
        self.positions = array("f")
        self.normals = array("f")
        self.indices = array("I")
        self.face_classes = b""
        self.vertex_classes = b""
        self.colors = None          # sRGB bytes per vertex (photo colors)
        self.uvs = None             # textured mesh only, glTF convention (v down)
        self.face_keyframes = None  # textured mesh only: keyframe id per face, -1 = no photo
        self.atlas_size = (0, 0)
        self.bounds = ((0.0, 0.0, 0.0), (0.0, 0.0, 0.0))

    @property
    def vertex_count(self):
        return len(self.positions) // 3

    @property
    def face_count(self):
        return len(self.indices) // 3


def parse_archive(data):
    """MeshArchive (RoomScanner/MeshArchive.swift), versions 1-4. Returns (base mesh, textured mesh or None)."""
    offset = 0

    def take(n):
        nonlocal offset
        if offset + n > len(data):
            raise ValueError("mesh archive is truncated")
        chunk = data[offset:offset + n]
        offset += n
        return chunk

    def u32():
        return struct.unpack("<I", take(4))[0]

    def arr(code, count):
        a = array(code)
        a.frombytes(take(count * a.itemsize))
        if sys.byteorder != "little":
            a.byteswap()
        return a

    if u32() != ARCHIVE_MAGIC:
        raise ValueError("not a mesh archive")
    version = u32()
    if not 1 <= version <= 4:
        raise ValueError(f"unsupported mesh archive version {version}")
    vertex_count = u32()
    index_count = u32()
    bmin = tuple(arr("f", 3))
    bmax = tuple(arr("f", 3))
    base = Mesh()
    base.bounds = (bmin, bmax)
    base.positions = arr("f", vertex_count * 3)
    base.normals = arr("f", vertex_count * 3)
    base.indices = arr("I", index_count)
    base.face_classes = take(index_count // 3)
    base.vertex_classes = take(vertex_count)
    flags = u32() if version >= 2 else 0
    if flags & 1:
        base.colors = take(vertex_count * 3)
    textured = None
    if version >= 3 and flags & 2:
        t = Mesh()
        tv = u32()
        ti = u32()
        t.atlas_size = (u32(), u32())
        t.positions = arr("f", tv * 3)
        t.normals = arr("f", tv * 3)
        t.uvs = arr("f", tv * 2)
        t.indices = arr("I", ti)
        t.face_classes = take(ti // 3)
        if version >= 4 and flags & 4:
            t.face_keyframes = arr("i", ti // 3)
        t.bounds = base.bounds
        textured = t
    return base, textured


class Package:
    def __init__(self, path):
        self.path = os.path.abspath(path)
        base = os.path.basename(self.path.rstrip("\\/"))
        self.name = base[:-4] if base.lower().endswith(".zip") else base
        self.zip = None
        self.prefix = ""
        self.names = set()
        self.root = None
        self.cache = {}
        if os.path.isdir(self.path):
            for folder, _dirs, files in os.walk(self.path):
                if "report.json" in files:
                    self.root = folder
                    break
            if self.root is None:
                raise SystemExit(f"No report.json in {path}")
        elif os.path.isfile(self.path):
            self.zip = zipfile.ZipFile(self.path)
            self.names = {n for n in self.zip.namelist() if not n.startswith("__MACOSX")}
            reports = [n for n in self.names if n == "report.json" or n.endswith("/report.json")]
            if not reports:
                raise SystemExit(f"No report.json in {path}")
            self.prefix = min(reports, key=len)[: -len("report.json")]
        else:
            raise SystemExit(f"Not found: {path}")
        self.out = os.path.join(OUT_ROOT, self.name)

    def read(self, name):
        if self.zip is not None:
            full = self.prefix + name
            return self.zip.read(full) if full in self.names else None
        full = os.path.join(self.root, *name.split("/"))
        if not os.path.isfile(full):
            return None
        with open(full, "rb") as f:
            return f.read()

    def json(self, name):
        if name not in self.cache:
            data = self.read(name)
            self.cache[name] = None if data is None else json.loads(data.decode("utf-8"))
        return self.cache[name]

    def image(self, name):
        data = self.read(name)
        if data is None:
            return None
        img = Image.open(io.BytesIO(data))
        img.load()
        return img.convert("RGB")

    @property
    def report(self):
        return self.json("report.json") or {}

    @property
    def processing(self):
        return self.json("processing.json")

    def models(self):
        if "models" not in self.cache:
            data = self.read("mesh.bin")
            self.cache["models"] = parse_archive(data) if data else (None, None)
        return self.cache["models"]

    def atlas(self):
        if "atlas" not in self.cache:
            self.cache["atlas"] = self.image("atlas.jpg")
        return self.cache["atlas"]

    def scaffold(self):
        if "scaffold" not in self.cache:
            data = self.read("scaffold.bin")
            self.cache["scaffold"] = parse_archive(data)[0] if data else None
        return self.cache["scaffold"]

    def keyframes(self):
        """capture.json keyframes, each with 'aligned' (the corrected transform, when processing.json has it)."""
        if "keyframes" not in self.cache:
            manifest = self.json("capture.json") or {}
            frames = manifest.get("keyframes", [])
            aligned = {}
            processing = self.processing or {}
            alignment = processing.get("alignment") or {}
            for k in alignment.get("keyframes", []):
                aligned[k["id"]] = k
            dropped = set(alignment.get("droppedKeyframes") or [])
            photo_alignment = processing.get("photoAlignment") or {}
            grid = (photo_alignment.get("warpColumns"), photo_alignment.get("warpRows"))
            grid = grid if all(grid) else None
            for k in frames:
                a = aligned.get(k["id"])
                k["aligned"] = a["transform"] if a else None
                k["shiftMM"] = num(a["shiftMM"]) if a else None
                k["angleDegrees"] = num(a["angleDegrees"]) if a else None
                # Of that, how far lining the photos up with each other moved it (newer builds).
                k["photoShiftMM"] = num(a["photoShiftMM"]) if a and "photoShiftMM" in a else None
                k["photoAngleDegrees"] = num(a["photoAngleDegrees"]) if a and "photoAngleDegrees" in a else None
                # The photo's warp grid (x, y offset per grid point, full-resolution pixels), if it was bent.
                k["warp"] = a.get("warp") if a else None
                k["warpGrid"] = grid if k["warp"] else None
                # Left out by alignment (couldn't be lined up): not used for the model or texture.
                k["dropped"] = k["id"] in dropped
            self.cache["keyframes"] = frames
        return self.cache["keyframes"]

    def keyframe(self, ident):
        for k in self.keyframes():
            if k["id"] == ident:
                return k
        return None

    def depth_frames(self):
        return self.json("depth_frames.json") or []

    def photo(self, keyframe):
        stem = os.path.splitext(keyframe["image"])[0]
        return self.image(f"photos/{stem}.jpg")

    def depth(self, keyframe):
        """(width, height, millimeters list, confidence list) or None."""
        stem = os.path.splitext(keyframe["depth"])[0]
        data = self.read(f"depth/{stem}.depth")
        if data is None:
            return None
        raw = zlib.decompress(data, -15)
        w, h = keyframe["depthWidth"], keyframe["depthHeight"]
        values = array("H")
        values.frombytes(raw[: w * h * 2])
        if sys.byteorder != "little":
            values.byteswap()
        return w, h, [v & 0x3FFF for v in values], [v >> 14 for v in values]


# --------------------------------------------------------------------------------------------------
# Cameras and the renderer

class Camera:
    """Pinhole (or orthographic) camera. right/up/forward are world unit vectors; a point d = p - eye lands
    at x = cx + fx * (d.right) / (d.forward), y = cy - fy * (d.up) / (d.forward) (ARKit's convention)."""

    def __init__(self, eye, right, up, forward, width, height, fx, fy, cx, cy, ortho=False):
        self.eye = tuple(eye)
        self.right = tuple(right)
        self.up = tuple(up)
        self.forward = tuple(forward)
        self.width = int(width)
        self.height = int(height)
        self.fx, self.fy, self.cx, self.cy = fx, fy, cx, cy
        self.ortho = ortho

    @classmethod
    def look_at(cls, eye, target, width, height, hfov=70.0):
        f = normalize(sub(target, eye))
        r = normalize(cross(f, (0.0, 1.0, 0.0)))
        if r == (0.0, 0.0, 0.0):
            r = (1.0, 0.0, 0.0)
        u = cross(r, f)
        focal = (width / 2) / math.tan(math.radians(hfov) / 2)
        return cls(eye, r, u, f, width, height, focal, focal, width / 2, height / 2)

    @classmethod
    def top_down(cls, center, top, right, width, height, extent_right, extent_up):
        forward = (0.0, -1.0, 0.0)
        up = cross(right, forward)
        s = min(width / extent_right, height / extent_up)
        return cls((center[0], top, center[2]), right, up, forward, width, height, s, s, width / 2, height / 2,
                   ortho=True)

    @classmethod
    def from_keyframe(cls, transform, intrinsics, image_size, size):
        t, k = transform, intrinsics
        sx = size[0] / image_size[0]
        sy = size[1] / image_size[1]
        return cls((t[12], t[13], t[14]), (t[0], t[1], t[2]), (t[4], t[5], t[6]), (-t[8], -t[9], -t[10]),
                   size[0], size[1], k[0] * sx, k[4] * sy, k[6] * sx, k[7] * sy)

    def project(self, p):
        d = sub(p, self.eye)
        x, y, z = dot(d, self.right), dot(d, self.up), dot(d, self.forward)
        if self.ortho:
            return self.cx + self.fx * x, self.cy - self.fy * y, z
        if z < NEAR:
            return None
        return self.cx + self.fx * x / z, self.cy - self.fy * y / z, z


def project_all(mesh, cam):
    p = mesh.positions
    ex, ey, ez = cam.eye
    rx, ry, rz = cam.right
    ux, uy, uz = cam.up
    fx_, fy_, fz_ = cam.forward
    fx, fy, cx, cy = cam.fx, cam.fy, cam.cx, cam.cy
    n = mesh.vertex_count
    sx = [0.0] * n
    sy = [0.0] * n
    sz = [0.0] * n
    ortho = cam.ortho
    for i, (x, y, z) in enumerate(zip(p[0::3], p[1::3], p[2::3])):
        dx, dy, dz = x - ex, y - ey, z - ez
        depth = dx * fx_ + dy * fy_ + dz * fz_
        a = dx * rx + dy * ry + dz * rz
        b = dx * ux + dy * uy + dz * uz
        sz[i] = depth
        if ortho:
            sx[i] = cx + fx * a
            sy[i] = cy - fy * b
        elif depth > NEAR:
            sx[i] = cx + fx * a / depth
            sy[i] = cy - fy * b / depth
    return sx, sy, sz


def visible_faces(mesh, cam, sx, sy, sz, cull=True, keep=None):
    """Faces in front of the camera and on screen, sorted far to near: [(depth sum, face)]."""
    idx = mesh.indices
    nrm = mesh.normals
    pos = mesh.positions
    w, h = cam.width, cam.height
    ex, ey, ez = cam.eye
    fx_, fy_, fz_ = cam.forward
    ortho = cam.ortho
    result = []
    for f in range(mesh.face_count):
        a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
        za, zb, zc = sz[a], sz[b], sz[c]
        if not ortho and (za <= NEAR or zb <= NEAR or zc <= NEAR):
            continue
        xa, xb, xc = sx[a], sx[b], sx[c]
        if (xa < 0 and xb < 0 and xc < 0) or (xa > w and xb > w and xc > w):
            continue
        ya, yb, yc = sy[a], sy[b], sy[c]
        if (ya < 0 and yb < 0 and yc < 0) or (ya > h and yb > h and yc > h):
            continue
        if keep is not None and not keep(f):
            continue
        if cull:
            nx = nrm[3 * a] + nrm[3 * b] + nrm[3 * c]
            ny = nrm[3 * a + 1] + nrm[3 * b + 1] + nrm[3 * c + 1]
            nz = nrm[3 * a + 2] + nrm[3 * b + 2] + nrm[3 * c + 2]
            if ortho:
                facing = -(nx * fx_ + ny * fy_ + nz * fz_)
            else:
                facing = nx * (ex - pos[3 * a]) + ny * (ey - pos[3 * a + 1]) + nz * (ez - pos[3 * a + 2])
            if facing <= 0:
                continue
        result.append((za + zb + zc, f))
    result.sort(reverse=True)
    return result


def render(mesh, cam, shade=None, atlas=None, cull=True, keep=None, background=MISSING):
    """Flat colors per face (shade(f) -> rgb) or, with an atlas, the texture per pixel."""
    sx, sy, sz = project_all(mesh, cam)
    faces = visible_faces(mesh, cam, sx, sy, sz, cull, keep)
    idx = mesh.indices
    if atlas is None:
        img = Image.new("RGB", (cam.width, cam.height), background)
        draw = ImageDraw.Draw(img)
        for _, f in faces:
            a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
            color = shade(f)
            draw.polygon(((sx[a], sy[a]), (sx[b], sy[b]), (sx[c], sy[c])), fill=color, outline=color)
        return img

    # Texture: an ID buffer of the nearest face per pixel, then perspective-correct UVs per pixel.
    ids = Image.new("RGB", (cam.width, cam.height), (0, 0, 0))
    draw = ImageDraw.Draw(ids)
    uv = mesh.uvs
    data = []
    for k, (_, f) in enumerate(faces, start=1):
        a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
        color = (k & 255, (k >> 8) & 255, (k >> 16) & 255)
        draw.polygon(((sx[a], sy[a]), (sx[b], sy[b]), (sx[c], sy[c])), fill=color, outline=color)
        x0, y0 = sx[a], sy[a]
        e1x, e1y = sx[b] - x0, sy[b] - y0
        e2x, e2y = sx[c] - x0, sy[c] - y0
        area = e1x * e2y - e1y * e2x
        inv = 1.0 / area if abs(area) > 1e-12 else 0.0
        if cam.ortho:
            q0 = q1 = q2 = 1.0
        else:
            q0, q1, q2 = 1.0 / sz[a], 1.0 / sz[b], 1.0 / sz[c]
        data.append((x0, y0, e1x, e1y, e2x, e2y, inv, q0, q1, q2,
                     uv[2 * a] * q0, uv[2 * b] * q1, uv[2 * c] * q2,
                     uv[2 * a + 1] * q0, uv[2 * b + 1] * q1, uv[2 * c + 1] * q2))
    buffer = ids.tobytes()
    w, h = cam.width, cam.height
    out = bytearray(bytes(background) * (w * h))
    aw, ah = atlas.size
    pixels = atlas.load()
    last = -1
    x0 = y0 = e1x = e1y = e2x = e2y = inv = q0 = q1 = q2 = u0 = u1 = u2 = v0 = v1 = v2 = 0.0
    for y in range(h):
        py = y + 0.5
        row = y * w * 3
        for x in range(w):
            o = row + 3 * x
            k = buffer[o] | (buffer[o + 1] << 8) | (buffer[o + 2] << 16)
            if k == 0:
                continue
            if k != last:
                last = k
                x0, y0, e1x, e1y, e2x, e2y, inv, q0, q1, q2, u0, u1, u2, v0, v1, v2 = data[k - 1]
            dx = x + 0.5 - x0
            dy = py - y0
            l1 = (dx * e2y - dy * e2x) * inv
            l2 = (e1x * dy - e1y * dx) * inv
            l1 = 0.0 if l1 < 0.0 else (1.0 if l1 > 1.0 else l1)
            l2 = 0.0 if l2 < 0.0 else (1.0 if l2 > 1.0 else l2)
            s = l1 + l2
            if s > 1.0:
                l1 /= s
                l2 /= s
            l0 = 1.0 - l1 - l2
            q = l0 * q0 + l1 * q1 + l2 * q2
            tx = int((l0 * u0 + l1 * u1 + l2 * u2) / q * aw)
            ty = int((l0 * v0 + l1 * v1 + l2 * v2) / q * ah)
            tx = 0 if tx < 0 else (aw - 1 if tx >= aw else tx)
            ty = 0 if ty < 0 else (ah - 1 if ty >= ah else ty)
            out[o:o + 3] = pixels[tx, ty]
    return Image.frombytes("RGB", (w, h), bytes(out))


# --------------------------------------------------------------------------------------------------
# Coloring

def face_normal(mesh, f):
    idx, n = mesh.indices, mesh.normals
    a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
    return normalize((n[3 * a] + n[3 * b] + n[3 * c], n[3 * a + 1] + n[3 * b + 1] + n[3 * c + 1],
                      n[3 * a + 2] + n[3 * b + 2] + n[3 * c + 2]))


def light_for(cam):
    return normalize(add(scale(cam.forward, -1.0), (0.0, 0.6, 0.0)))


def shade_plain(mesh, cam):
    """A key light from behind the camera and a weaker one from the side. One-sided, so faces whose normal
    points away from the light (a ceiling, or a flipped normal) stay dark."""
    key = light_for(cam)
    fill = normalize(add(cam.right, scale(cam.up, 0.5)))

    def shade(f):
        n = face_normal(mesh, f)
        g = int(45 + 170 * max(0.0, dot(n, key)) + 60 * max(0.0, dot(n, fill)))
        g = min(255, g)
        return (g, g, g)
    return shade


def shade_surface(mesh, cam):
    light = light_for(cam)
    classes = mesh.face_classes

    def shade(f):
        c = classes[f] if f < len(classes) else 0
        base = SURFACE_COLORS[c] if c < len(SURFACE_COLORS) else SURFACE_COLORS[0]
        k = 0.45 + 0.55 * abs(dot(face_normal(mesh, f), light))
        return (int(base[0] * k), int(base[1] * k), int(base[2] * k))
    return shade


def shade_photo(mesh):
    colors, idx = mesh.colors, mesh.indices

    def shade(f):
        a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
        return ((colors[3 * a] + colors[3 * b] + colors[3 * c]) // 3,
                (colors[3 * a + 1] + colors[3 * b + 1] + colors[3 * c + 1]) // 3,
                (colors[3 * a + 2] + colors[3 * b + 2] + colors[3 * c + 2]) // 3)
    return shade


def keyframe_color(ident):
    if ident < 0:
        return (60, 60, 60)
    r, g, b = colorsys.hsv_to_rgb((ident * 0.61803398875) % 1.0, 0.65 + 0.3 * ((ident * 7) % 3) / 2, 0.95)
    return (int(r * 255), int(g * 255), int(b * 255))


def shade_patches(mesh, cam, highlight=None):
    light = light_for(cam)
    ids = mesh.face_keyframes

    def shade(f):
        ident = ids[f]
        if highlight is not None:
            base = (255, 90, 40) if ident == highlight else (110, 110, 110)
        else:
            base = keyframe_color(ident)
        k = 0.6 + 0.4 * abs(dot(face_normal(mesh, f), light))
        return (int(base[0] * k), int(base[1] * k), int(base[2] * k))
    return shade


def turbo(x):
    x = min(max(x, 0.0), 1.0)
    r = 0.13572138 + x * (4.61539260 + x * (-42.66032258 + x * (132.13108234 + x * (-152.94239396 + x * 59.28637943))))
    g = 0.09140261 + x * (2.19418839 + x * (4.84296658 + x * (-14.18503333 + x * (4.27729857 + x * 2.82956604))))
    b = 0.10667330 + x * (12.64194608 + x * (-60.58204836 + x * (110.36276771 + x * (-89.90310912 + x * 27.34824973))))
    return tuple(int(255 * min(max(v, 0.0), 1.0)) for v in (r, g, b))


TURBO = [turbo(i / 255) for i in range(256)]


# --------------------------------------------------------------------------------------------------
# Room frame and standard views

class Room:
    """Wall directions (a1, a2: horizontal unit vectors) and the extents of the scan along them."""

    def __init__(self, mesh):
        pos, idx = mesh.positions, mesh.indices
        step = max(1, mesh.face_count // 80000)
        s4 = c4 = 0.0
        for f in range(0, mesh.face_count, step):
            a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
            pa = (pos[3 * a], pos[3 * a + 1], pos[3 * a + 2])
            e1 = sub((pos[3 * b], pos[3 * b + 1], pos[3 * b + 2]), pa)
            e2 = sub((pos[3 * c], pos[3 * c + 1], pos[3 * c + 2]), pa)
            n = cross(e1, e2)
            horizontal = math.hypot(n[0], n[2])
            if horizontal < 3 * abs(n[1]):
                continue  # not a wall-like face
            angle = 4 * math.atan2(n[2], n[0])
            s4 += horizontal * math.sin(angle)
            c4 += horizontal * math.cos(angle)
        yaw = math.atan2(s4, c4) / 4 if (s4 or c4) else 0.0
        self.a1 = (math.cos(yaw), 0.0, math.sin(yaw))
        self.a2 = (-math.sin(yaw), 0.0, math.cos(yaw))
        self.yaw_degrees = math.degrees(yaw)
        vstep = max(1, mesh.vertex_count // 100000)
        d1, d2, ys = [], [], []
        for i in range(0, mesh.vertex_count, vstep):
            p = (pos[3 * i], pos[3 * i + 1], pos[3 * i + 2])
            d1.append(dot(p, self.a1))
            d2.append(dot(p, self.a2))
            ys.append(p[1])
        self.lo1, self.hi1 = percentile(d1, 0.5), percentile(d1, 99.5)
        self.lo2, self.hi2 = percentile(d2, 0.5), percentile(d2, 99.5)
        self.floor, self.top = percentile(ys, 0.5), percentile(ys, 99.5)
        m1, m2 = (self.lo1 + self.hi1) / 2, (self.lo2 + self.hi2) / 2
        c = add(scale(self.a1, m1), scale(self.a2, m2))
        self.center = (c[0], (self.floor + self.top) / 2, c[2])
        self.size1 = self.hi1 - self.lo1
        self.size2 = self.hi2 - self.lo2
        self.height = self.top - self.floor


def standard_views(room, width, height):
    """[(name, camera, cull, keep factory or None)]"""
    views = []
    margin = 1.08
    views.append(("plan", Camera.top_down(room.center, room.top + 1.0, room.a1, width, height,
                                         room.size1 * margin + 0.2, room.size2 * margin + 0.2), False, "plan"))
    diagonal = math.sqrt(room.size1 ** 2 + room.size2 ** 2 + room.height ** 2)
    target = (room.center[0], room.floor + room.height * 0.35, room.center[2])
    distance = (diagonal / 2) / math.tan(math.radians(25)) * 1.05
    for i, (s1, s2) in enumerate(((1, 1), (-1, 1), (-1, -1), (1, -1)), start=1):
        direction = normalize(add(add(scale(room.a1, s1 * room.size1), scale(room.a2, s2 * room.size2)),
                                  (0.0, 1.1 * max(room.size1, room.size2), 0.0)))
        eye = add(target, scale(direction, distance))
        views.append((f"iso{i}", Camera.look_at(eye, target, width, height, hfov=50), True, None))
    eye_height = room.floor + min(1.5, room.height * 0.6)
    for i, (axis, extent) in enumerate(((room.a1, room.size1), (room.a2, room.size2),
                                        (scale(room.a1, -1), room.size1), (scale(room.a2, -1), room.size2)), start=1):
        back = max(0.0, extent / 2 - 0.25)
        eye = (room.center[0] - axis[0] * back, eye_height, room.center[2] - axis[2] * back)
        look = (eye[0] + axis[0], eye_height - 0.12, eye[2] + axis[2])
        views.append((f"wall{i}", Camera.look_at(eye, look, width, height, hfov=90), True, None))
    return views


def plan_filter(mesh, room):
    """Hides the ceiling and everything above 2 m (or 80 % of the height) for plan views."""
    limit = room.floor + min(2.0, 0.8 * room.height)
    pos, idx, classes = mesh.positions, mesh.indices, mesh.face_classes

    def keep(f):
        if f < len(classes) and classes[f] == CEILING:
            return False
        a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
        return (pos[3 * a + 1] + pos[3 * b + 1] + pos[3 * c + 1]) / 3 <= limit
    return keep


def mode_mesh(pkg, mode):
    """The mesh and how to draw it in a mode: (mesh, shade factory(cam) or None, atlas or None)."""
    base, textured = pkg.models()
    if mode == "texture":
        if textured is None or pkg.atlas() is None:
            return None, "no texture in this package"
        return textured, None
    if mode == "patches":
        if textured is None or textured.face_keyframes is None:
            return None, "no per-face keyframes (made by an older app version: reprocess, then export again)"
        return textured, lambda cam: shade_patches(textured, cam)
    if mode == "photo":
        if base is None or base.colors is None:
            return None, "no photo colors"
        return base, lambda cam: shade_photo(base)
    if mode == "surface":
        return base, lambda cam: shade_surface(base, cam)
    if mode == "plain":
        return base, lambda cam: shade_plain(base, cam)
    if mode == "arkit":
        scaffold = pkg.scaffold()
        if scaffold is None:
            return None, "no ARKit mesh (scaffold.bin) in this package"
        return scaffold, lambda cam: shade_surface(scaffold, cam)
    if mode == "back":
        if not pkg.depth_frames():
            return None, "no camera path (depth_frames.json) in this package"
        return base, lambda cam: shade_back(pkg, base, cam)
    return None, f"unknown mode {mode}"


def label(img, text, xy=(8, 6)):
    draw = ImageDraw.Draw(img)
    try:
        font = ImageFont.load_default(size=18)
    except TypeError:
        font = ImageFont.load_default()
    x, y = xy
    for dx, dy in ((-1, 0), (1, 0), (0, -1), (0, 1)):
        draw.text((x + dx, y + dy), text, fill=(0, 0, 0), font=font)
    draw.text((x, y), text, fill=(255, 255, 255), font=font)
    return img


# --------------------------------------------------------------------------------------------------
# Commands

def cmd_render(pkg, args):
    os.makedirs(pkg.out, exist_ok=True)
    width, height = parse_size(args.size)
    base, _ = pkg.models()
    if base is None:
        sys.exit("The package has no mesh.bin")
    room = Room(base)
    views = standard_views(room, width, height)
    wanted = expand_views(args.views, [v[0] for v in views])
    modes = [m.strip() for m in args.mode.split(",") if m.strip()]
    written = []
    for mode in modes:
        mesh, how = mode_mesh(pkg, mode)
        if mesh is None:
            print(f"skip {mode}: {how}")
            continue
        for name, cam, cull, keep_kind in views:
            if name not in wanted:
                continue
            started = time.time()
            keep = plan_filter(mesh, room) if keep_kind == "plan" else None
            if mode == "texture":
                img = render(mesh, cam, atlas=pkg.atlas(), cull=cull, keep=keep)
            else:
                img = render(mesh, cam, shade=how(cam), cull=cull, keep=keep)
            label(img, f"{mode} {name}")
            path = os.path.join(pkg.out, f"{mode}_{name}.png")
            img.save(path)
            written.append(path)
            print(f"{path}  ({time.time() - started:.1f} s)")
    return written


def warp_offset(k, x, y, size):
    """The keyframe's warp offset at (x, y) in pixels of a photo of `size` (photo alignment's grid, bilinear)."""
    warp, grid = k.get("warp"), k.get("warpGrid")
    if not warp or not grid:
        return 0.0, 0.0
    columns, rows = grid
    gx = min(max(x * (columns - 1) / size[0], 0.0), columns - 1.0)
    gy = min(max(y * (rows - 1) / size[1], 0.0), rows - 1.0)
    i = min(int(gx), columns - 2)
    j = min(int(gy), rows - 2)
    tx, ty = gx - i, gy - j
    n = j * columns + i
    du = dv = 0.0
    for m, w in ((n, (1 - tx) * (1 - ty)), (n + 1, tx * (1 - ty)), (n + columns, (1 - tx) * ty),
                 (n + columns + 1, tx * ty)):
        du += w * warp[2 * m]
        dv += w * warp[2 * m + 1]
    return du * size[0] / k["width"], dv * size[1] / k["height"]


def warp_photo(photo, k):
    """The photo as the texture samples it: the pixel shown at q is the photo's pixel at q + warp(q)."""
    grid = k.get("warpGrid")
    if not k.get("warp") or not grid:
        return photo
    columns, rows = grid
    w, h = photo.size
    xs = [round(i * w / (columns - 1)) for i in range(columns)]
    ys = [round(j * h / (rows - 1)) for j in range(rows)]

    def source(x, y):
        du, dv = warp_offset(k, x, y, photo.size)
        return x + du, y + dv

    data = []
    for j in range(rows - 1):
        for i in range(columns - 1):
            x0, x1, y0, y1 = xs[i], xs[i + 1], ys[j], ys[j + 1]
            data.append(((x0, y0, x1, y1), source(x0, y0) + source(x0, y1) + source(x1, y1) + source(x1, y0)))
    return photo.transform(photo.size, Image.MESH, data, Image.BILINEAR)


def cmd_photo(pkg, args):
    os.makedirs(pkg.out, exist_ok=True)
    _, textured = pkg.models()
    written = []
    for ident in args.ids:
        k = pkg.keyframe(ident)
        if k is None:
            print(f"keyframe {ident}: not in capture.json")
            continue
        photo = pkg.photo(k)
        if photo is None:
            print(f"keyframe {ident}: no photo in the package")
            continue
        transform = k["aligned"] or k["transform"]
        cam = Camera.from_keyframe(transform, k["intrinsics"], (k["width"], k["height"]), photo.size)
        panels = [label(photo.copy(), f"photo {ident}")]
        if k.get("warp"):
            # Bent by photo alignment: compare the model with the photo as the texture samples it.
            photo = warp_photo(photo, k)
            panels.append(label(photo.copy(), f"photo {ident} bent as the texture uses it"))
        if textured is not None and pkg.atlas() is not None:
            model = render(textured, cam, atlas=pkg.atlas(), cull=True)
            panels.append(label(model.copy(), "model from this camera"))
            panels.append(label(Image.blend(photo, model, 0.5), "blend: edges should line up"))
        depth = pkg.depth(k)
        if depth is not None:
            w, h, mm, conf = depth
            img = Image.new("RGB", (w, h))
            img.putdata([(0, 0, 0) if d == 0 else
                         tuple(int(v * (0.45 if c == 0 else (0.75 if c == 1 else 1.0)))
                               for v in TURBO[min(255, int(d / 5000 * 255))])
                         for d, c in zip(mm, conf)])
            panels.append(label(img.resize(photo.size, Image.NEAREST), "depth 0-5 m (dark: low confidence)"))
        if textured is not None and textured.face_keyframes is not None:
            used = render(textured, cam, shade=shade_patches(textured, cam, highlight=ident), cull=True)
            share = sum(1 for v in textured.face_keyframes if v == ident)
            panels.append(label(Image.blend(photo, used, 0.55), f"orange: texture from this photo ({share} faces)"))
            patches = render(textured, cam, shade=shade_patches(textured, cam), cull=True)
            panels.append(label(patches, "texture patches (one color per photo)"))
        sheet = grid(panels, columns=3, cell=(640, 480))
        path = os.path.join(pkg.out, f"photo_{ident}.png")
        sheet.save(path)
        written.append(path)
        print(path)
    return written


def cmd_path(pkg, args):
    os.makedirs(pkg.out, exist_ok=True)
    width, height = parse_size(args.size)
    base, textured = pkg.models()
    if base is None:
        sys.exit("The package has no mesh.bin")
    room = Room(base)
    name, cam, _, _ = standard_views(room, width, height)[0]
    mesh = textured if textured is not None and pkg.atlas() is not None else base
    keep = plan_filter(mesh, room)
    if mesh is textured:
        img = render(mesh, cam, atlas=pkg.atlas(), cull=False, keep=keep)
    else:
        img = render(mesh, cam, shade=shade_plain(mesh, cam), cull=False, keep=keep)
    img = Image.blend(img, Image.new("RGB", img.size, (255, 255, 255)), 0.35)
    draw = ImageDraw.Draw(img)
    points = []
    for frame in pkg.depth_frames():
        t = frame["transform"]
        q = cam.project((t[12], t[13], t[14]))
        points.append((q[0], q[1]))
    if len(points) > 1:
        draw.line(points, fill=(220, 30, 30), width=2)
    for k in pkg.keyframes():
        t = k["aligned"] or k["transform"]
        eye = (t[12], t[13], t[14])
        forward = normalize((-t[8], 0.0, -t[10]))
        p = cam.project(eye)
        q = cam.project(add(eye, scale(forward, 0.35)))
        draw.line((p[0], p[1], q[0], q[1]), fill=(255, 200, 0), width=2)
        draw.ellipse((p[0] - 3, p[1] - 3, p[0] + 3, p[1] + 3), fill=(255, 200, 0))
        if k["id"] % 10 == 0:
            draw.text((p[0] + 4, p[1] + 2), str(k["id"]), fill=(0, 0, 0))
    label(img, "red: camera path (depth frames), yellow: photos (every 10th numbered)")
    path = os.path.join(pkg.out, "path.png")
    img.save(path)
    print(path)
    return [path]


def camera_rate(times):
    """30 or 60 (frames per second) from frame timestamps: at 60 fps some gaps are odd multiples of
    1/60 s, at 30 fps none are. None when there are too few gaps."""
    gaps = [b - a for a, b in zip(times, times[1:]) if 0 < b - a < 1.0]
    steps = [round(g * 60) for g in gaps if abs(g * 60 - round(g * 60)) < 0.15]
    if len(steps) < 20:
        return None
    odd = sum(1 for n in steps if n % 2 == 1)
    return 60 if odd > len(steps) * 0.05 else 30


def cmd_info(pkg, args):
    r = pkg.report
    app = r.get("app", {})
    print(f"Package   {pkg.path}")
    print(f"Made      {r.get('created', '?')}  name: {r.get('name') or '-'}")
    print(f"App       {app.get('version', '?')} ({app.get('build', '?')}) commit {app.get('commit') or '?'}"
          f" on {app.get('device', '?')} {app.get('system', '')}")
    print(f"Settings  {r.get('currentSettings', {})}")
    lo, hi = r.get("boundsMin", [0, 0, 0]), r.get("boundsMax", [0, 0, 0])
    print(f"Mesh      {r.get('vertices', 0):,} vertices, {r.get('triangles', 0):,} triangles, "
          f"bounds {hi[0] - lo[0]:.2f} x {hi[1] - lo[1]:.2f} x {hi[2] - lo[2]:.2f} m (x, y up, z)")
    types = r.get("surfaceTypes", {})
    total = sum(types.values()) or 1
    print("Surfaces  " + ", ".join(f"{k} {v / total:.0%}" for k, v in sorted(types.items(), key=lambda kv: -kv[1])))
    tex = r.get("textured")
    if tex:
        print(f"Texture   {tex['atlasWidth']}x{tex['atlasHeight']}, {tex['atlasBytes'] / 1e6:.1f} MB, "
              f"{tex['triangles']:,} triangles, {tex['photosUsed']} photos used, "
              f"{tex['facesWithoutPhoto']:,} faces without photo")
    cap = r.get("capture")
    if cap:
        print(f"Capture   {cap['keyframes']} keyframes, {cap['depthFrames']} depth frames, "
              f"{cap['bytes'] / 1e6:.0f} MB raw; package has {cap['photos']} photos, {cap['depthMaps']} depth maps")
    print("Notes")
    for note in r.get("notes", []):
        print(f"  - {note}")

    warnings = []
    p = pkg.processing
    if p:
        print(f"Processing  detail {p.get('meshDetail')}, align {p.get('alignFrames')}, run {p.get('date')}")
        secs = p.get("seconds", {})
        print("  seconds   " + ", ".join(f"{k} {num(v):.1f}" for k, v in sorted(secs.items())))
        a = p.get("alignment")
        if a:
            print(f"  alignment {a['alignedKeyframes']} photos, {a['alignedDepthFrames']} depth frames aligned; "
                  f"median shift {num(a['medianShiftMM']):.1f} mm; distance to ARKit mesh "
                  f"{num(a['errorBeforeMM']):.1f} -> {num(a['errorAfterMM']):.1f} mm")
            dropped_depth = set(a.get("droppedDepthFrames") or [])
            dropped_photos = a.get("droppedKeyframes") or []
            all_shifts = [num(v, 0.0) for v in a.get("depthShiftsMM", [])]
            shifts = [v for i, v in enumerate(all_shifts) if i not in dropped_depth]
            if shifts:
                print(f"  depth-frame shifts mm: median {percentile(shifts, 50):.1f}, 90% {percentile(shifts, 90):.1f}, "
                      f"max {max(shifts):.1f}")
            if "droppedDepthFrames" in a:
                print(f"  drift     {a.get('matchedFromNeighbors', 0)} frames matched from their neighbors' correction, "
                      f"{a.get('placedFromNeighbors', 0)} took a neighbor's correction; left out "
                      f"{len(dropped_photos)} photos and {len(dropped_depth)} depth frames")
                if dropped_photos:
                    print("            photos left out: " + ", ".join(f"#{i}" for i in dropped_photos[:30])
                          + (" ..." if len(dropped_photos) > 30 else ""))
            median_shift = num(a["medianShiftMM"], 0.0)
            if median_shift > 30:
                warnings.append(f"Tracking drifted a lot: frames had to move {median_shift:.0f} mm (a good scan: "
                                "10-25 mm). Run `poses` to see when; white walls and long scans drift most.")
                unaligned = sum(1 for v in all_shifts if v == 0)
                if "droppedDepthFrames" not in a and unaligned:
                    warnings.append(f"{unaligned} depth frames were used uncorrected although tracking drifted: "
                                    "walls may double. Reprocess with build b44ec43 or later.")
            moved = sorted(a.get("keyframes", []), key=lambda k: -num(k["shiftMM"], 0.0))[:5]
            if moved:
                print("  largest photo shifts: " + ", ".join(
                    f"#{k['id']} {num(k['shiftMM']):.0f} mm/{num(k['angleDegrees']):.1f} deg" for k in moved))
            if num(a["errorAfterMM"], 0.0) > num(a["errorBeforeMM"], 0.0):
                warnings.append("Alignment increased the distance to ARKit's mesh.")
        pa = p.get("photoAlignment")
        if pa:
            print(f"  photos    lined up with each other by what they show: {pa['moved']} of {pa['photos']} moved, "
                  f"median {num(pa['medianShiftMM']):.1f} mm / {num(pa['medianAngleDegrees']):.2f} deg, "
                  f"{pa['reverted']} kept their pose; {pa['points']:,} points on detail, "
                  f"{pa['observations']:,} views of them")
            print(f"            difference between the photos {num(pa['errorBefore']):.1f} -> "
                  f"{num(pa['errorAfter']):.1f} gray levels (rms, of 255)")
            photo_moved = sorted((k for k in (a or {}).get("keyframes", []) if "photoShiftMM" in k),
                                 key=lambda k: -num(k["photoShiftMM"], 0.0))[:5]
            if photo_moved and num(photo_moved[0]["photoShiftMM"], 0.0) > 0:
                print("  largest photo-alignment moves: " + ", ".join(
                    f"#{k['id']} {num(k['photoShiftMM']):.0f} mm/{num(k['photoAngleDegrees']):.2f} deg"
                    for k in photo_moved))
            if "warped" in pa:
                print(f"  bending   {pa['warped']} photos bent by a warp grid ({pa.get('warpColumns')} x "
                      f"{pa.get('warpRows')} points), offsets median {num(pa.get('medianWarpPixels'), 0.0):.0f} px, "
                      f"largest {num(pa.get('largestWarpPixels'), 0.0):.0f} px (full photo); {pa.get('unbent', 0)} "
                      f"left unbent; difference {num(pa['errorBefore']):.1f} -> {num(pa.get('errorRigid')):.1f} "
                      f"(poses) -> {num(pa['errorAfter']):.1f} (bent)")
            if num(pa["errorAfter"], 0.0) > num(pa["errorBefore"], 0.0):
                warnings.append("Lining the photos up with each other made them agree less (the gray-level "
                                "difference grew).")
            if pa["photos"] and pa["reverted"] > 0.25 * pa["photos"]:
                warnings.append(f"{pa['reverted']} of {pa['photos']} photos could not be lined up with the others "
                                "(they would have moved too far or fit worse): check them with `photo`.")
        elif p.get("alignFrames") and a:
            warnings.append("The photos were matched to the mesh but not to each other (build before photo "
                            "alignment, or too little detail): texture edges can zigzag where the texture "
                            "switches photos. Reprocess with a current build.")
        fu = p.get("fusion")
        if fu:
            print(f"  fusion    voxel {num(fu['voxelSize']) * 100:.0f} cm, truncation {num(fu['truncation']) * 100:.0f} cm, "
                  f"{fu['blocks']:,} blocks, {fu['depthFrames']} frames, prior sign {num(fu['priorNormalSign']):+.0f}; "
                  f"triangles {fu['extractedTriangles']:,} extracted -> {fu['afterCleanupTriangles']:,} after cleanup "
                  f"-> {fu['finalTriangles']:,} final")
            if "depthBlocks" in fu:
                print(f"            {fu['depthBlocks']:,} of the blocks only for surface the depth frames saw "
                      f"(outside ARKit's mesh; {fu.get('supportCells', 0):,} cells of 4 cm seen by >= 3 frames)")
            else:
                warnings.append("Fusion allocated voxels only around ARKit's mesh (build before e48ae16): thin "
                                "things ARKit missed, like chair legs, can't appear. Reprocess with a newer build.")
            if "filledHoles" in fu:
                print(f"            {fu['filledHoles']:,} small holes closed ({num(fu.get('filledArea'), 0.0):.2f} m2)")
            if "backFacingTriangles" in fu:
                print(f"            {fu['backFacingTriangles']:,} inside-out triangles removed "
                      f"({num(fu.get('backFacingArea'), 0.0):.2f} m2 of ghost sheets behind the walls)")
            if num(fu["priorNormalSign"], 1) < 0:
                warnings.append("ARKit's normals pointed away from the cameras (prior was flipped).")
        gains = p.get("gains", [])
        if gains:
            channel = list(zip(*[[num(v) for v in g["rgb"]] for g in gains]))
            print("  gains     " + ", ".join(f"{c} {min(v):.2f}-{max(v):.2f}" for c, v in zip("RGB", channel)))
            extreme = [g["id"] for g in gains if any(num(v) > 1.45 or num(v) < 0.68 for v in g["rgb"])]
            if extreme:
                print(f"  photos at the gain limits: {extreme[:20]}{' ...' if len(extreme) > 20 else ''}")
    else:
        warnings.append("No processing.json: the model was built by an older app version or has no raw capture. "
                        "Reprocess it with the current version, then make the debug package again.")

    keyframes = pkg.keyframes()
    if keyframes:
        blur = [num(k.get("motionBlur"), 0.0) for k in keyframes]
        pitches = [math.degrees(math.asin(max(-1.0, min(1.0, -(k["aligned"] or k["transform"])[9]))))
                   for k in keyframes]
        sizes = sorted({f"{k['width']}x{k['height']}" for k in keyframes})
        span = keyframes[-1]["timestamp"] - keyframes[0]["timestamp"]
        # 12 MP mode stores stills as HEIC; video frames (and the fallback) as JPEG.
        stills = [k for k in keyframes if k["image"].lower().endswith(".heic")]
        kind = (f"{len(stills)} stills" if len(stills) == len(keyframes)
                else f"{len(keyframes)} photos ({len(stills)} stills, {len(keyframes) - len(stills)} video frames)"
                if stills else f"{len(keyframes)} video frames")
        print(f"Photos    {kind} ({', '.join(sizes)}) over {span:.0f} s; motion blur px median "
              f"{percentile(blur, 50):.1f}, max {max(blur):.1f}")
        small = [k for k in stills if max(k["width"], k["height"]) < 3000]
        if small:
            warnings.append(f"{len(small)} stills are only {small[0]['width']}x{small[0]['height']} instead of "
                            "4032x3024: the camera ran in its default mode, where ARKit bins high-res stills to "
                            "3 MP (fixed in e48ae16). Reprocessing can't change this; scan again.")
        up20 = sum(1 for v in pitches if v > 20)
        print(f"  camera pitch deg (up +): min {min(pitches):.0f}, median {percentile(pitches, 50):.0f}, "
              f"max {max(pitches):.0f}; up > 20: {up20}, up > 25: {sum(1 for v in pitches if v > 25)}, "
              f"down < -25: {sum(1 for v in pitches if v < -25)}")
        if max(pitches) < 25:
            warnings.append("No photo looked up more than 25 degrees: the tops of the walls and the ceiling are "
                            "barely photographed.")
        elif len(keyframes) >= 20 and up20 * 10 < len(keyframes):
            warnings.append(f"Only {up20} of {len(keyframes)} photos look up more than 20 degrees: high walls, "
                            "upper corners and the ceiling end up missing or blurry. Point the phone up at them.")
        worst = sorted(keyframes, key=lambda k: -num(k.get("motionBlur"), 0.0))[:5]
        print("  most blurred: " + ", ".join(f"#{k['id']} {num(k['motionBlur']):.1f}px" for k in worst))
    frames = pkg.depth_frames()
    if frames:
        times = [f["t"] for f in frames]
        positions = [(f["transform"][12], f["transform"][13], f["transform"][14]) for f in frames]
        walked = sum(length(sub(b, a)) for a, b in zip(positions, positions[1:]))
        pitches = [math.degrees(math.asin(max(-1.0, min(1.0, -f["transform"][9])))) for f in frames]
        heights = [p[1] for p in positions]
        # A depth frame is only saved once the phone moved 2 cm or turned 2 degrees, so a gap while the
        # phone was still loses nothing; a gap across a real move (lost tracking, a pause) does.
        still, lost = [], []
        for i in range(1, len(frames)):
            gap = times[i] - times[i - 1]
            if gap <= 0.6:
                continue
            a, b = frames[i - 1]["transform"], frames[i]["transform"]
            moved = length(sub(positions[i], positions[i - 1]))
            turned = math.degrees(math.acos(max(-1.0, min(1.0, a[8] * b[8] + a[9] * b[9] + a[10] * b[10]))))
            (lost if moved > 0.1 or turned > 10 else still).append(gap)
        print(f"Depth     {len(frames)} frames over {times[-1] - times[0]:.0f} s, path {walked:.1f} m, camera height "
              f"{min(heights):.2f}-{max(heights):.2f} m; pitch min {min(pitches):.0f}, max {max(pitches):.0f} deg")
        print(f"  gaps > 0.6 s: {len(still)} while the phone hardly moved ({sum(still):.0f} s, nothing lost), "
              f"{len(lost)} across a move of > 10 cm or 10 deg ({sum(lost):.0f} s, pauses or lost tracking)")
        if lost:
            warnings.append(f"{len(lost)} depth-frame gaps span a real move ({sum(lost):.0f} s): depth is missing "
                            "there (pauses, lost tracking, or the phone moved too fast).")
        fps = camera_rate(times)
        if fps:
            print(f"  camera    about {fps} frames per second (from the frame timestamps)")
            if fps == 30:
                warnings.append("The camera ran at 30 frames per second (12 MP mode): ARKit's tracking drifts more "
                                "than at 60. Check with `poses`; for whole rooms, 12 MP photos off is safer.")
    _, textured = pkg.models()
    if textured is not None and textured.face_keyframes is not None:
        counts = {}
        for v in textured.face_keyframes:
            counts[v] = counts.get(v, 0) + 1
        none = counts.pop(-1, 0)
        top = sorted(counts.items(), key=lambda kv: -kv[1])[:8]
        print(f"Texture   faces per photo, top: " + ", ".join(f"#{k} {v:,}" for k, v in top))
        unused = [k["id"] for k in keyframes if k["id"] not in counts]
        print(f"  {len(counts)} photos used, {len(unused)} unused; {none / max(1, textured.face_count):.1%} faces without photo")
        if none / max(1, textured.face_count) > 0.05:
            warnings.append("More than 5 % of the faces have no photo (gray patches).")
    elif textured is not None:
        warnings.append("The texture has no per-face keyframes (older app version): reprocess for patch views.")
    base, _ = pkg.models()
    if base is not None and pkg.depth_frames():
        for which, what, mesh in (("model", "the model", base), ("arkit", "ARKit's mesh", pkg.scaffold())):
            if mesh is None:
                continue
            faces, area, whole = back_facing(pkg, which)
            share = area / whole if whole > 0 else 0.0
            print(f"Inside-out  {area:.2f} m2 ({share:.1%}) of {what} faces away from every camera "
                  f"({len(faces):,} triangles)")
            if which == "model" and (area > 0.5 or share > 0.01):
                warnings.append(f"{area:.1f} m2 of the model faces away from every camera: ghost sheets behind the "
                                "walls (frames that saw a wall in different places) that stand in front of the walls "
                                "seen from outside. `render --mode back` shows them; builds after bb2203c remove them.")
    print("Warnings" if warnings else "Warnings  none")
    for w in warnings:
        print(f"  ! {w}")


# --------------------------------------------------------------------------------------------------
# Inside-out faces: the free side points away from every camera, as in the app's
# FusedMeshBuilder.removeBackFacing (its own-normal test: the face's normal and its vertex normals both face
# away; the app also tests normals averaged over the surface around, which catches the sheets' ridges). No
# depth frame saw them from the front; fusion makes them where frames saw a wall in different places (an
# inside-out sheet a few cm behind the wall).

BACK_MARGIN = 0.02  # a camera must lie at least this far in front of a face's plane (m)


def camera_positions(pkg):
    return [(f["transform"][12], f["transform"][13], f["transform"][14]) for f in pkg.depth_frames()]


def extreme_cameras(cameras, directions=512):
    """The cameras farthest out in `directions` directions spread evenly over the sphere."""
    golden = math.pi * (3 - math.sqrt(5))
    chosen = set()
    for i in range(directions):
        y = 1 - (2 * i + 1) / directions
        r = math.sqrt(max(0.0, 1 - y * y))
        dx, dz = r * math.cos(golden * i), r * math.sin(golden * i)
        chosen.add(max(range(len(cameras)),
                       key=lambda k: dx * cameras[k][0] + y * cameras[k][1] + dz * cameras[k][2]))
    return [cameras[k] for k in sorted(chosen)]


def back_facing_chunk(job):
    """Faces start..end-1 of the model or ARKit's mesh: [(face, area)] of the inside-out ones and the area of
    all of them (worker process)."""
    path, which, start, end, extremes, cameras = job
    pkg = worker_package(path)
    mesh = pkg.models()[0] if which == "model" else pkg.scaffold()
    pos, nor, idx = mesh.positions, mesh.normals, mesh.indices
    found = []
    whole = 0.0
    for f in range(start, end):
        a, b, c = 3 * idx[3 * f], 3 * idx[3 * f + 1], 3 * idx[3 * f + 2]
        ux, uy, uz = pos[b] - pos[a], pos[b + 1] - pos[a + 1], pos[b + 2] - pos[a + 2]
        vx, vy, vz = pos[c] - pos[a], pos[c + 1] - pos[a + 1], pos[c + 2] - pos[a + 2]
        area = 0.5 * math.sqrt((uy * vz - uz * vy) ** 2 + (uz * vx - ux * vz) ** 2 + (ux * vy - uy * vx) ** 2)
        whole += area
        sx, sy, sz = nor[a] + nor[b] + nor[c], nor[a + 1] + nor[b + 1] + nor[c + 1], nor[a + 2] + nor[b + 2] + nor[c + 2]
        gx, gy, gz = uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx
        if gx * sx + gy * sy + gz * sz < 0:  # the final mesh may be wound the other way (matchWinding)
            gx, gy, gz = -gx, -gy, -gz
        centre = ((pos[a] + pos[b] + pos[c]) / 3, (pos[a + 1] + pos[b + 1] + pos[c + 1]) / 3,
                  (pos[a + 2] + pos[b + 2] + pos[c + 2]) / 3)
        if faces_away((gx, gy, gz), centre, extremes, cameras) and faces_away((sx, sy, sz), centre, extremes, cameras):
            found.append((f, area))
    return found, whole


def faces_away(n, centre, extremes, cameras):
    """Whether no camera lies BACK_MARGIN or more in front of the plane through `centre` with normal `n`."""
    length = math.sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2])
    if length < 1e-12:
        return False
    nx, ny, nz = n[0] / length, n[1] / length, n[2] / length
    level = nx * centre[0] + ny * centre[1] + nz * centre[2] + BACK_MARGIN
    if any(nx * k[0] + ny * k[1] + nz * k[2] > level for k in extremes):
        return False
    return not any(nx * k[0] + ny * k[1] + nz * k[2] > level for k in cameras)


def back_facing(pkg, which="model"):
    """(set of face indices, their area m2, area of the whole mesh m2): the faces of the model ("model") or
    ARKit's mesh ("arkit") that face away from every depth-frame camera."""
    key = f"back_{which}"
    if key not in pkg.cache:
        mesh = pkg.models()[0] if which == "model" else pkg.scaffold()
        cameras = camera_positions(pkg)
        faces, area, whole = set(), 0.0, 0.0
        if mesh is not None and cameras and mesh.face_count:
            extremes = extreme_cameras(cameras)
            step = max(20000, mesh.face_count // (2 * (os.cpu_count() or 1)) + 1)
            jobs = [(pkg.path, which, s, min(s + step, mesh.face_count), extremes, cameras)
                    for s in range(0, mesh.face_count, step)]
            for found, total in run_jobs(back_facing_chunk, jobs):
                whole += total
                for f, a in found:
                    faces.add(f)
                    area += a
        pkg.cache[key] = (faces, area, whole)
    return pkg.cache[key]


def shade_back(pkg, mesh, cam):
    """Plain shading with the inside-out faces in red."""
    plain = shade_plain(mesh, cam)
    faces = back_facing(pkg, "model")[0]

    def shade(f):
        return BACK_COLOR if f in faces else plain(f)
    return shade


# --------------------------------------------------------------------------------------------------
# Missing surface: what ARKit's mesh and the keyframe depth maps saw that the model lacks, and its holes

CELL = 0.02          # edge of the occupancy cells surfaces are compared in (m)
EMPTY = 1.0e9        # depth-buffer value where no face was drawn
ON_MODEL, FRONT, BEHIND, NO_MODEL = 0, 1, 2, 3
WHERE = {FRONT: "in front of the model", BEHIND: "behind the model (seen through it)",
         NO_MODEL: "where the model has no surface"}
_OFF = 1 << 20
_MASK = (1 << 21) - 1
_AROUND = [(dx << 42) + (dy << 21) + dz for dx in (-1, 0, 1) for dy in (-1, 0, 1) for dz in (-1, 0, 1)]


def cell_key(x, y, z):
    """One integer per CELL-sized cube (21 bits per axis); neighbors differ by the _AROUND offsets."""
    inv = 1.0 / CELL
    return ((math.floor(x * inv) + _OFF) << 42) | ((math.floor(y * inv) + _OFF) << 21) | (math.floor(z * inv) + _OFF)


def cell_center(key):
    return (((key >> 42) - _OFF + 0.5) * CELL, (((key >> 21) & _MASK) - _OFF + 0.5) * CELL,
            ((key & _MASK) - _OFF + 0.5) * CELL)


def mat_mul(a, b):
    """Product of two column-major 4x4 matrices (16-lists)."""
    return [sum(a[k * 4 + r] * b[c * 4 + k] for k in range(4)) for c in range(4) for r in range(4)]


def rigid_inverse(m):
    """Inverse of a column-major rigid transform."""
    out = [0.0] * 16
    for c in range(3):
        for r in range(3):
            out[c * 4 + r] = m[r * 4 + c]
    for r in range(3):
        out[12 + r] = -(m[r * 4] * m[12] + m[r * 4 + 1] * m[13] + m[r * 4 + 2] * m[14])
    out[15] = 1.0
    return out


def corrected_depth_transform(k):
    """The keyframe's depth camera moved by its photo's alignment: (aligned · original⁻¹) · depthTransform."""
    if not k.get("aligned"):
        return list(k["depthTransform"])
    return mat_mul(mat_mul(k["aligned"], rigid_inverse(k["transform"])), k["depthTransform"])


def depth_camera(k, transform):
    fx, fy, cx, cy = k["depthIntrinsics"]
    t = transform
    return Camera((t[12], t[13], t[14]), (t[0], t[1], t[2]), (t[4], t[5], t[6]), (-t[8], -t[9], -t[10]),
                  k["depthWidth"], k["depthHeight"], fx, fy, cx, cy)


def depth_buffer(mesh, cam, keep=None):
    """Per pixel, the view-axis distance of the nearest face (Pillow "F" image, EMPTY where none)."""
    sx, sy, sz = project_all(mesh, cam)
    img = Image.new("F", (cam.width, cam.height), EMPTY)
    draw = ImageDraw.Draw(img)
    idx = mesh.indices
    for _, f in visible_faces(mesh, cam, sx, sy, sz, cull=False, keep=keep):
        a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
        z = (sz[a] + sz[b] + sz[c]) / 3
        draw.polygon(((sx[a], sy[a]), (sx[b], sy[b]), (sx[c], sy[c])), fill=z, outline=z)
    return img


def triangle_cells(pos, idx, f):
    """The keys of the cells triangle f passes through (sampled every 0.6 cell); empty for NaN, infinite
    or broken (longer than 2 m) triangles."""
    inv = 1.0 / CELL
    floor = math.floor
    a, b, c = 3 * idx[3 * f], 3 * idx[3 * f + 1], 3 * idx[3 * f + 2]
    ax, ay, az = pos[a], pos[a + 1], pos[a + 2]
    bx, by, bz = pos[b] - ax, pos[b + 1] - ay, pos[b + 2] - az
    cx, cy, cz = pos[c] - ax, pos[c + 1] - ay, pos[c + 2] - az
    longest = max(bx * bx + by * by + bz * bz, cx * cx + cy * cy + cz * cz,
                  (cx - bx) ** 2 + (cy - by) ** 2 + (cz - bz) ** 2)
    if not longest < 4.0 or not abs(ax) + abs(ay) + abs(az) < 1e4:
        return set()
    n = int(math.sqrt(longest) / (0.6 * CELL)) + 1
    keys = set()
    for i in range(n + 1):
        u = i / n
        for j in range(n + 1 - i):
            v = j / n
            keys.add(((floor((ax + bx * u + cx * v) * inv) + _OFF) << 42)
                     | ((floor((ay + by * u + cy * v) * inv) + _OFF) << 21)
                     | (floor((az + bz * u + cz * v) * inv) + _OFF))
    return keys


def surface_cells(mesh):
    """{cell key: surface class} of every cell the mesh's triangles pass through."""
    pos, idx, classes = mesh.positions, mesh.indices, mesh.face_classes
    count = len(classes)
    cells = {}
    for f in range(mesh.face_count):
        cls = classes[f] if f < count else 0
        for key in triangle_cells(pos, idx, f):
            if key not in cells:
                cells[key] = cls
    return cells


def dilate(keys):
    """The cells and their 26 neighbors: everything within about one to two cells of a surface."""
    near = set()
    for key in keys:
        near.update(key + d for d in _AROUND)
    return near


_WORKER_PACKAGES = {}


def worker_package(path):
    """The package opened once per worker process."""
    pkg = _WORKER_PACKAGES.get(path)
    if pkg is None:
        pkg = Package(path)
        _WORKER_PACKAGES.clear()
        _WORKER_PACKAGES[path] = pkg
    return pkg


def run_jobs(function, jobs, workers=0):
    """function(job) for every job, in worker processes when there are several."""
    workers = max(1, min(workers or os.cpu_count() or 1, len(jobs)))
    if workers > 1 and len(jobs) > 4:
        from multiprocessing import Pool
        with Pool(workers) as pool:
            return list(pool.imap_unordered(function, jobs))
    return [function(job) for job in jobs]


def depth_observations(job):
    """One keyframe's depth map against the model, for `missing` (runs in worker processes): returns
    (keyframe id, number of samples, [(cell key, where)]) for every step-th pixel with confidence and
    depth in range. `where` says whether the sample lies on, in front of or behind the model seen from
    the depth camera, or where the model has nothing."""
    path, ident, step, min_confidence, max_depth = job
    pkg = worker_package(path)
    base, _ = pkg.models()
    k = pkg.keyframe(ident)
    depth = pkg.depth(k) if k is not None else None
    if depth is None or base is None:
        return ident, 0, []
    w, h, mm, conf = depth
    t = corrected_depth_transform(k)
    cam = depth_camera(k, t)
    zbuf = depth_buffer(base, cam).load()
    fx, fy, cx, cy = k["depthIntrinsics"]
    inv = 1.0 / CELL
    floor = math.floor
    samples = 0
    out = []
    for y in range(step // 2, h, step):
        for x in range(step // 2, w, step):
            i = y * w + x
            if conf[i] < min_confidence:
                continue
            z = mm[i] * 0.001
            if z <= 0.1 or z > max_depth:
                continue
            samples += 1
            px = (x + 0.5 - cx) * z / fx
            py = (cy - (y + 0.5)) * z / fy
            wx = t[0] * px + t[4] * py - t[8] * z + t[12]
            wy = t[1] * px + t[5] * py - t[9] * z + t[13]
            wz = t[2] * px + t[6] * py - t[10] * z + t[14]
            model = zbuf[x, y]
            tolerance = 0.03 + 0.01 * z
            if model >= EMPTY:
                where = NO_MODEL
            elif z < model - tolerance:
                where = FRONT
            elif z > model + tolerance:
                where = BEHIND
            else:
                where = ON_MODEL
            out.append((((floor(wx * inv) + _OFF) << 42) | ((floor(wy * inv) + _OFF) << 21)
                        | (floor(wz * inv) + _OFF), where))
    return ident, samples, out


def clusters_of(keys):
    """Connected groups (26-neighborhood) of cells, largest first."""
    left = set(keys)
    groups = []
    while left:
        seed = left.pop()
        group = [seed]
        stack = [seed]
        while stack:
            key = stack.pop()
            for d in _AROUND:
                n = key + d
                if n in left:
                    left.remove(n)
                    group.append(n)
                    stack.append(n)
        groups.append(group)
    groups.sort(key=len, reverse=True)
    return groups


def describe_cells(group, room):
    """Size, place and shape of a group of cells, in words."""
    centers = [cell_center(k) for k in group]
    lo = [min(c[i] for c in centers) - CELL / 2 for i in range(3)]
    hi = [max(c[i] for c in centers) + CELL / 2 for i in range(3)]
    mid = tuple((lo[i] + hi[i]) / 2 for i in range(3))
    d1 = [dot(c, room.a1) for c in centers]
    d2 = [dot(c, room.a2) for c in centers]
    width = max(d1) - min(d1) + CELL
    depth = max(d2) - min(d2) + CELL
    height = hi[1] - lo[1]
    shape = ""
    if height > 3 * max(width, depth) and height > 0.12:
        shape = ", thin and upright (a leg, pole or pipe?)"
    elif max(width, depth) > 3 * max(height, min(width, depth)) and max(width, depth) > 0.12:
        shape = ", long and thin (an edge, rail or cable?)"
    return (f"{len(group) * CELL * CELL:.3f} m² ({len(group)} cells), {width * 100:.0f} × {depth * 100:.0f} cm wide, "
            f"{height * 100:.0f} cm tall, {lo[1] - room.floor:.2f}–{hi[1] - room.floor:.2f} m above the floor, "
            f"center ({mid[0]:.2f}, {mid[1]:.2f}, {mid[2]:.2f}){shape}"), mid


def boundary_loops(mesh, tolerance=0.0005):
    """The model's open edges after joining vertices at the same position (chunk borders duplicate them),
    chained into loops: [{"points", "perimeter", "area", "center", "class"}], largest area first."""
    pos, idx, classes = mesh.positions, mesh.indices, mesh.face_classes
    inv = 1.0 / tolerance
    ids = {}
    welded = array("i", [0]) * mesh.vertex_count
    points = []
    for v in range(mesh.vertex_count):
        x, y, z = pos[3 * v], pos[3 * v + 1], pos[3 * v + 2]
        key = (round(x * inv), round(y * inv), round(z * inv)) if abs(x) + abs(y) + abs(z) < 1e6 else ("bad", v)
        w = ids.get(key)
        if w is None:
            w = len(points)
            ids[key] = w
            points.append((x, y, z))
        welded[v] = w
    count = {}
    owner = {}  # directed edge (u << 32 | v) -> face
    for f in range(mesh.face_count):
        a, b, c = welded[idx[3 * f]], welded[idx[3 * f + 1]], welded[idx[3 * f + 2]]
        if a == b or b == c or a == c:
            continue
        for u, v in ((a, b), (b, c), (c, a)):
            key = (u << 32) | v if u < v else (v << 32) | u
            count[key] = count.get(key, 0) + 1
            owner[(u << 32) | v] = f
    following = {}
    mask = (1 << 32) - 1
    for edge, f in owner.items():
        u, v = edge >> 32, edge & mask
        key = edge if u < v else (v << 32) | u
        if count[key] == 1:
            following.setdefault(u, []).append((v, f))
    loops = []
    while following:
        start = next(iter(following))
        chain = [start]
        faces = []
        current = start
        while True:
            options = following.get(current)
            if not options:
                break
            nxt, f = options.pop()
            if not options:
                del following[current]
            faces.append(f)
            if nxt == start:
                break
            chain.append(nxt)
            current = nxt
        if len(chain) < 3:
            continue
        ring = [points[i] for i in chain]
        perimeter = sum(length(sub(ring[(i + 1) % len(ring)], ring[i])) for i in range(len(ring)))
        nx = ny = nz = 0.0
        for i in range(len(ring)):
            p, q = ring[i], ring[(i + 1) % len(ring)]
            nx += (p[1] - q[1]) * (p[2] + q[2])
            ny += (p[2] - q[2]) * (p[0] + q[0])
            nz += (p[0] - q[0]) * (p[1] + q[1])
        votes = {}
        for f in faces:
            cls = classes[f] if f < len(classes) else 0
            votes[cls] = votes.get(cls, 0) + 1
        center = tuple(sum(p[i] for p in ring) / len(ring) for i in range(3))
        loops.append({"points": ring, "perimeter": perimeter, "area": 0.5 * math.sqrt(nx * nx + ny * ny + nz * nz),
                      "center": center, "class": max(votes, key=votes.get) if votes else 0})
    loops.sort(key=lambda loop: -loop["area"])
    return loops


def cmd_missing(pkg, args):
    """Where ARKit's mesh or the keyframe depth maps have surface that the model lacks, and the model's holes."""
    os.makedirs(pkg.out, exist_ok=True)
    started = time.time()
    base, _ = pkg.models()
    if base is None:
        sys.exit("The package has no mesh.bin")
    room = Room(base)
    model_cells = surface_cells(base)
    near_model = dilate(model_cells)
    print(f"Model     {base.face_count:,} triangles in {len(model_cells):,} cells of {CELL * 100:.0f} cm "
          f"({time.time() - started:.0f} s)")
    result = {"arkit_missing": [], "arkit_missing_area": 0.0, "missing": [], "see_through_cells": 0, "loops": []}

    # 1. ARKit's mesh: its triangles away from the model.
    scaffold = pkg.scaffold()
    scaffold_cells = {}
    if scaffold is None:
        print("ARKit     no scaffold.bin in the package")
    else:
        scaffold_cells = surface_cells(scaffold)
        pos, idx, classes = scaffold.positions, scaffold.indices, scaffold.face_classes
        by_class = {}
        lost = set()
        for f in range(scaffold.face_count):
            a, b, c = idx[3 * f], idx[3 * f + 1], idx[3 * f + 2]
            pa = (pos[3 * a], pos[3 * a + 1], pos[3 * a + 2])
            pb = (pos[3 * b], pos[3 * b + 1], pos[3 * b + 2])
            pc = (pos[3 * c], pos[3 * c + 1], pos[3 * c + 2])
            center = ((pa[0] + pb[0] + pc[0]) / 3, (pa[1] + pb[1] + pc[1]) / 3, (pa[2] + pb[2] + pc[2]) / 3)
            if not abs(center[0]) + abs(center[1]) + abs(center[2]) < 1e4:
                continue
            if cell_key(*center) in near_model:
                continue
            area = 0.5 * length(cross(sub(pb, pa), sub(pc, pa)))
            cls = classes[f] if f < len(classes) else 0
            by_class[cls] = by_class.get(cls, 0.0) + area
            lost.update(k for k in triangle_cells(pos, idx, f) if k not in near_model)
        total = sum(by_class.values())
        result["arkit_missing_area"] = total
        result["arkit_missing"] = [cell_center(k) for k in lost]
        parts = ", ".join(f"{SURFACES[c] if c < len(SURFACES) else c} {a:.2f}"
                          for c, a in sorted(by_class.items(), key=lambda kv: -kv[1]) if a >= 0.005)
        print(f"ARKit     {total:.2f} m² of ARKit's mesh is not in the model{': ' + parts if parts else ''}")
        for n, group in enumerate(clusters_of(lost)[:args.top], start=1):
            if len(group) < 3:
                break
            text, _ = describe_cells(group, room)
            print(f"  {n:2d}. {text}")

    # 2. The keyframe depth maps: samples away from the model, by where they lie against it.
    keyframes = [k for k in pkg.keyframes() if not k.get("dropped")][::max(1, args.every)]
    jobs = [(pkg.path, k["id"], args.step, args.confidence, args.max_depth) for k in keyframes]
    seen = {}  # cell key -> [photos, front, behind, no model]
    samples = matched = 0
    if jobs and pkg.depth(keyframes[0]) is not None:
        outputs = run_jobs(depth_observations, jobs, args.jobs)
        for _, count, observations in outputs:
            samples += count
            mine = {}
            for key, where in observations:
                if where == ON_MODEL or key in near_model:
                    matched += 1
                    continue
                mine.setdefault(key, [0, 0, 0])[where - 1] += 1
            for key, votes in mine.items():
                entry = seen.setdefault(key, [0, 0, 0, 0])
                entry[0] += 1
                entry[1 + max(range(3), key=lambda i: votes[i])] += 1
        groups = {FRONT: [], BEHIND: [], NO_MODEL: []}
        for key, (photos, front, behind, nothing) in seen.items():
            if photos >= args.min_views:
                where = max(((front, FRONT), (nothing, NO_MODEL), (behind, BEHIND)))[1]
                groups[where].append(key)
        print(f"Depth     {len(jobs)} depth maps, every {args.step}. pixel, confidence ≥ {args.confidence}, up to "
              f"{args.max_depth:g} m: {samples:,} samples, {matched / max(1, samples):.1%} on the model "
              f"({time.time() - started:.0f} s)")
        for where in (FRONT, NO_MODEL, BEHIND):
            print(f"  seen by ≥ {args.min_views} photos {WHERE[where]}: ≈ {len(groups[where]) * CELL * CELL:.2f} m² "
                  f"({len(groups[where]):,} cells)")
        result["see_through_cells"] = len(groups[BEHIND])
        missing = groups[FRONT] + groups[NO_MODEL]
        print("  largest pieces the model lacks (in front of it or where it has nothing):")
        for n, group in enumerate(clusters_of(missing)[:args.top], start=1):
            if len(group) < 3:
                break
            text, mid = describe_cells(group, room)
            photos = max(seen[k][0] for k in group)
            arkit = {}
            for key in group:
                for d in _AROUND:
                    cls = scaffold_cells.get(key + d)
                    if cls is not None:
                        arkit[cls] = arkit.get(cls, 0) + 1
                        break
            share = sum(arkit.values()) / len(group)
            had = (f"ARKit's mesh has {share:.0%} of it ({SURFACES[max(arkit, key=arkit.get)]})" if arkit
                   else "ARKit's mesh has none of it")
            front = sum(1 for k in group if seen[k][1] >= seen[k][3])
            print(f"  {n:2d}. {text}; up to {photos} photos; {'mostly in front of the model' if front * 2 >= len(group) else 'mostly where the model has nothing'}; {had}")
            result["missing"].append({"center": mid, "cells": len(group), "front": front * 2 >= len(group),
                                      "arkit_share": share})
        missing_points = [cell_center(k) for k in missing]
    else:
        missing_points = []
        print("Depth     no keyframe depth maps in the package")

    # 3. Holes: open edges of the model.
    loops = boundary_loops(base)
    result["loops"] = loops
    sizes = [0, 0, 0, 0]
    for loop in loops:
        p = loop["perimeter"]
        sizes[0 if p < 0.1 else (1 if p < 0.5 else (2 if p < 2.0 else 3))] += 1
    print(f"Holes     {len(loops):,} open-edge loops after joining duplicated vertices: {sizes[0]} tiny (< 10 cm "
          f"around), {sizes[1]} small (10–50 cm), {sizes[2]} medium (0.5–2 m), {sizes[3]} large (> 2 m; the "
          f"longest are usually the edge of what was scanned)")
    longest = max((loop["perimeter"] for loop in loops), default=0)
    shown = 0
    for loop in loops:
        if loop["perimeter"] >= longest and len(loops) > 1:
            continue
        if shown >= args.top or loop["area"] < 0.0004:
            break
        shown += 1
        c = loop["center"]
        cls = SURFACES[loop["class"]] if loop["class"] < len(SURFACES) else loop["class"]
        print(f"  {shown:2d}. {loop['area'] * 1e4:.0f} cm² ({loop['perimeter'] * 100:.0f} cm around) in {cls}, "
              f"{c[1] - room.floor:.2f} m above the floor, center ({c[0]:.2f}, {c[1]:.2f}, {c[2]:.2f})")

    # 4. Pictures: the model in gray, red = depth surface it lacks, cyan = ARKit surface it lacks,
    #    yellow = open edges.
    if args.views != "none":
        width, height = parse_size(args.size)
        views = standard_views(room, width, height)
        wanted = expand_views(args.views, [v[0] for v in views])
        limit = room.floor + min(2.0, 0.8 * room.height)
        for name, cam, cull, keep_kind in views:
            if name not in wanted:
                continue
            keep = plan_filter(base, room) if keep_kind == "plan" else None
            img = render(base, cam, shade=shade_plain(base, cam), cull=cull, keep=keep)
            img = Image.blend(img, Image.new("RGB", img.size, (255, 255, 255)), 0.25)
            zbuf = depth_buffer(base, cam, keep=keep).load()
            draw = ImageDraw.Draw(img)

            def shown_at(p):
                if keep_kind == "plan" and p[1] > limit:
                    return None
                q = cam.project(p)
                if q is None:
                    return None
                x, y = int(q[0]), int(q[1])
                if not (0 <= x < cam.width and 0 <= y < cam.height):
                    return None
                if q[2] > zbuf[x, y] + 0.05 + 0.02 * abs(q[2]):
                    return None
                return x, y

            for points, color in ((result["arkit_missing"], (0, 200, 230)), (missing_points, (235, 20, 20))):
                for p in points:
                    at = shown_at(p)
                    if at:
                        draw.rectangle((at[0] - 1, at[1] - 1, at[0] + 1, at[1] + 1), fill=color)
            for loop in loops:
                if loop["perimeter"] < 0.1:
                    continue
                ring = loop["points"]
                for i in range(len(ring)):
                    p, q = ring[i], ring[(i + 1) % len(ring)]
                    mid = ((p[0] + q[0]) / 2, (p[1] + q[1]) / 2, (p[2] + q[2]) / 2)
                    if shown_at(mid):
                        a, b = cam.project(p), cam.project(q)
                        if a and b:
                            draw.line((a[0], a[1], b[0], b[1]), fill=(255, 215, 0), width=2)
            label(img, f"missing {name}: red = depth saw it, cyan = ARKit had it, yellow = open edges")
            path = os.path.join(pkg.out, f"missing_{name}.png")
            img.save(path)
            print(path)
    print(f"done in {time.time() - started:.0f} s")
    return result


# --------------------------------------------------------------------------------------------------
# Helpers

# --------------------------------------------------------------------------------------------------
# poses: tracking quality

def depth_fit(depth, k, mesh, transform, step):
    """How far the keyframe's depth samples lie from the mesh seen from `transform` (its depth camera):
    (median signed mm, median distance mm, share within 2 cm, samples). Positive = depth behind the mesh.
    Samples more than 30 cm off don't count (they see something the mesh lacks)."""
    w, h, mm, conf = depth
    zbuf = depth_buffer(mesh, depth_camera(k, transform)).load()
    residuals = []
    for y in range(step // 2, h, step):
        for x in range(step // 2, w, step):
            i = y * w + x
            if conf[i] < 2:
                continue
            z = mm[i] * 0.001
            if z <= 0.2 or z > 4.0:
                continue
            model = zbuf[x, y]
            if model >= EMPTY:
                continue
            r = z - model
            if abs(r) < 0.3:
                residuals.append(r)
    if not residuals:
        return None
    residuals.sort()
    distances = sorted(abs(r) for r in residuals)
    return (residuals[len(residuals) // 2] * 1000, distances[len(distances) // 2] * 1000,
            sum(1 for d in distances if d < 0.02) / len(distances), len(residuals))


def pose_fit(job):
    """One keyframe against ARKit's mesh at its raw and its aligned depth pose (worker process)."""
    path, ident, step = job
    pkg = worker_package(path)
    k = pkg.keyframe(ident)
    depth = pkg.depth(k) if k is not None else None
    scaffold = pkg.scaffold()
    if depth is None or scaffold is None:
        return ident, None, None
    raw = depth_fit(depth, k, scaffold, list(k["depthTransform"]), step)
    aligned = depth_fit(depth, k, scaffold, corrected_depth_transform(k), step) if k.get("aligned") else None
    return ident, raw, aligned


def cmd_poses(pkg, args):
    """Tracking quality: each photo's depth against ARKit's mesh at its raw pose and after alignment."""
    started = time.time()
    if pkg.scaffold() is None:
        sys.exit("The package has no scaffold.bin (ARKit's mesh)")
    keyframes = sorted(pkg.keyframes(), key=lambda k: num(k.get("timestamp"), 0.0))[::max(1, args.every)]
    if not keyframes or pkg.depth(keyframes[0]) is None:
        sys.exit("The package has no depth maps")
    results = {ident: (raw, aligned) for ident, raw, aligned in
               run_jobs(pose_fit, [(pkg.path, k["id"], args.step) for k in keyframes], args.jobs)}
    t0 = num(keyframes[0].get("timestamp"), 0.0)
    print("Photo depth against ARKit's mesh: median distance in mm (share within 2 cm), "
          "at the raw pose and after alignment")
    print("   id   time s   raw          aligned      shift mm")
    rows = []
    for k in keyframes:
        raw, aligned = results.get(k["id"], (None, None))
        if raw is None:
            continue
        flag = "left out" if k.get("dropped") else ("no correction" if not k.get("shiftMM") else "")
        rows.append((num(k.get("timestamp"), 0.0) - t0, raw, aligned, k))
        after = f"{aligned[1]:6.1f} ({aligned[2]:.0%})" if aligned else "     -      "
        shift = num(k.get("shiftMM"), 0.0) if k.get("shiftMM") is not None else float("nan")
        if args.all or raw[1] > 25 or (aligned and aligned[1] > 20) or flag:
            print(f"  {k['id']:4d}  {rows[-1][0]:6.0f}   {raw[1]:6.1f} ({raw[2]:.0%})  {after}  {shift:6.0f}  {flag}")
    if not rows:
        sys.exit("No photo depth overlaps ARKit's mesh")
    print("  (only photos more than 25 mm off are listed; --all lists every one)" if not args.all else "")
    print("Over time (30 s steps): median raw -> aligned distance, mm")
    buckets = {}
    for t, raw, aligned, _ in rows:
        buckets.setdefault(int(t // 30), []).append((raw[1], aligned[1] if aligned else raw[1]))
    for b in sorted(buckets):
        values = buckets[b]
        print(f"  {b * 30:4d}-{b * 30 + 30:<4d} s  {percentile([v[0] for v in values], 50):6.1f} -> "
              f"{percentile([v[1] for v in values], 50):6.1f}  ({len(values)} photos)")
    raw_median = percentile([r[1][1] for r in rows], 50)
    used = [r for r in rows if not r[3].get("dropped")]
    aligned_median = percentile([(r[2] or r[1])[1] for r in used], 50) if used else float("nan")
    off = sum(1 for r in rows if r[1][1] > 40)
    print(f"Summary   raw {raw_median:.1f} mm, after alignment {aligned_median:.1f} mm (photos used); "
          f"{off} of {len(rows)} photos more than 40 mm off at their raw pose; {time.time() - started:.0f} s")
    if raw_median > 25:
        print(f"  ! ARKit's tracking drifted: at their raw pose the photos lie {raw_median:.0f} mm from ARKit's mesh "
              "(a good scan: about 10 mm). Walls double and the texture smears where frames stay off.")
    if aligned_median > 20:
        print(f"  ! Even after alignment the photos lie {aligned_median:.0f} mm off.")
    return {"raw": raw_median, "aligned": aligned_median, "rows": len(rows)}


def parse_size(text):
    try:
        w, h = text.lower().split("x")
        return int(w), int(h)
    except ValueError:
        sys.exit(f"--size must look like 1280x960, not {text}")


def expand_views(text, available):
    wanted = set()
    for item in (t.strip() for t in text.split(",")):
        if item == "all":
            wanted.update(available)
        elif item in ("iso", "walls"):
            wanted.update(v for v in available if v.startswith("iso" if item == "iso" else "wall"))
        elif item in available:
            wanted.add(item)
        elif item:
            sys.exit(f"Unknown view {item}; choose from all, iso, walls, {', '.join(available)}")
    return wanted


def grid(images, columns, cell):
    rows = (len(images) + columns - 1) // columns
    sheet = Image.new("RGB", (columns * cell[0], rows * cell[1]), (30, 30, 30))
    for i, img in enumerate(images):
        fitted = img.copy()
        fitted.thumbnail(cell)
        sheet.paste(fitted, ((i % columns) * cell[0], (i // columns) * cell[1]))
    return sheet


# --------------------------------------------------------------------------------------------------
# Self-test: a synthetic package in the same formats as the app's

def archive_bytes(base, textured):
    out = io.BytesIO()

    def u32(v):
        out.write(struct.pack("<I", v))

    def write(code, values):
        out.write(array(code, values).tobytes())

    flags = 1 | (2 if textured else 0) | (4 if textured and textured.face_keyframes is not None else 0)
    u32(ARCHIVE_MAGIC)
    u32(4)
    u32(base.vertex_count)
    u32(len(base.indices))
    write("f", base.bounds[0])
    write("f", base.bounds[1])
    write("f", base.positions)
    write("f", base.normals)
    write("I", base.indices)
    out.write(bytes(base.face_classes))
    out.write(bytes(base.vertex_classes))
    u32(flags)
    out.write(bytes(base.colors))
    if textured:
        u32(textured.vertex_count)
        u32(len(textured.indices))
        u32(textured.atlas_size[0])
        u32(textured.atlas_size[1])
        write("f", textured.positions)
        write("f", textured.normals)
        write("f", textured.uvs)
        write("I", textured.indices)
        out.write(bytes(textured.face_classes))
        if flags & 4:
            write("i", textured.face_keyframes)
    return out.getvalue()


HOLE = (1.25, 1.75, 1.0, 1.5)  # the self-test model's hole in wall 0: u and v ranges (m)
GHOST = (0.06, 0.6, 0.5, 1.0, 0.8)  # its inside-out sheet: behind wall 3 by, bottom, start z (runs to -z), length, height


def synthetic_room(step=0.05, hole=False, table=True, ghost=False):
    """A 3 x 4 x 2.5 m room turned by 20 degrees, with a table; every surface has its own atlas tile.
    `hole` cuts a 0.5 x 0.5 m hole into wall 0 (HOLE); `table=False` leaves the table out; `ghost` adds an
    inside-out sheet (GHOST) 6 cm behind wall 3, facing away from the room, as fusion makes from drift."""
    yaw = math.radians(20)
    ca, sa = math.cos(yaw), math.sin(yaw)

    def world(x, y, z):
        return (ca * x - sa * z, y, sa * x + ca * z)

    def rot(v):
        return (ca * v[0] - sa * v[2], v[1], sa * v[0] + ca * v[2])

    # (origin, axis u, axis v, size u, size v, normal, class, keyframe id)
    W, D, H = 3.0, 4.0, 2.5
    quads = [
        ((-W / 2, 0, -D / 2), (1, 0, 0), (0, 1, 0), W, H, (0, 0, 1), 1, 0),
        ((W / 2, 0, D / 2), (-1, 0, 0), (0, 1, 0), W, H, (0, 0, -1), 1, 1),
        ((-W / 2, 0, D / 2), (0, 0, -1), (0, 1, 0), D, H, (1, 0, 0), 1, 2),
        ((W / 2, 0, -D / 2), (0, 0, 1), (0, 1, 0), D, H, (-1, 0, 0), 1, 3),
        ((-W / 2, 0, D / 2), (1, 0, 0), (0, 0, -1), W, D, (0, 1, 0), 2, 4),
        ((-W / 2, H, -D / 2), (1, 0, 0), (0, 0, 1), W, D, (0, -1, 0), 3, -1),
        ((-0.5, 0.75, 0.3), (1, 0, 0), (0, 0, -1), 1.0, 0.6, (0, 1, 0), 4, 5),
    ]
    if not table:
        quads = quads[:6]
    if ghost:
        quads.append(((W / 2 + GHOST[0], GHOST[1], GHOST[2]), (0, 0, -1), (0, 1, 0), GHOST[3], GHOST[4],
                      (1, 0, 0), 1, -1))
    atlas_size = 1024
    tiles = 3
    tile = atlas_size // tiles
    atlas = Image.new("RGB", (atlas_size, atlas_size), (128, 128, 128))
    draw = ImageDraw.Draw(atlas)
    for q, quad in enumerate(quads):
        x0, y0 = (q % tiles) * tile, (q // tiles) * tile
        hue = q / len(quads)
        for gy in range(8):
            for gx in range(8):
                r, g, b = colorsys.hsv_to_rgb(hue, 0.5 + 0.4 * ((gx + gy) % 2), 0.55 + 0.4 * ((gx + gy) % 2))
                draw.rectangle((x0 + gx * tile // 8, y0 + gy * tile // 8, x0 + (gx + 1) * tile // 8 - 1,
                                y0 + (gy + 1) * tile // 8 - 1), fill=(int(r * 255), int(g * 255), int(b * 255)))
        draw.text((x0 + 10, y0 + 10), f"surface {q}", fill=(255, 255, 255))

    mesh = Mesh()
    positions, normals, uvs, indices, classes, keyframes, colors = [], [], [], [], [], [], []
    for q, (origin, u, v, su, sv, n, cls, kf) in enumerate(quads):
        nu, nv = max(1, round(su / step)), max(1, round(sv / step))
        first = len(positions) // 3
        x0, y0 = (q % tiles) * tile, (q // tiles) * tile
        for j in range(nv + 1):
            for i in range(nu + 1):
                p = (origin[0] + u[0] * su * i / nu + v[0] * sv * j / nv,
                     origin[1] + u[1] * su * i / nu + v[1] * sv * j / nv,
                     origin[2] + u[2] * su * i / nu + v[2] * sv * j / nv)
                positions.extend(world(*p))
                normals.extend(rot(n))
                uvs.extend(((x0 + 4 + (tile - 8) * i / nu) / atlas_size, (y0 + 4 + (tile - 8) * (1 - j / nv)) / atlas_size))
                colors.extend(SURFACE_COLORS[cls])
        for j in range(nv):
            for i in range(nu):
                if hole and q == 0 and HOLE[0] < (i + 0.5) * su / nu < HOLE[1] \
                        and HOLE[2] < (j + 0.5) * sv / nv < HOLE[3]:
                    continue
                a = first + j * (nu + 1) + i
                b, c, d = a + 1, a + nu + 2, a + nu + 1
                indices.extend((a, b, c, a, c, d))
                classes.extend((cls, cls))
                keyframes.extend((kf, kf))
    mesh.positions = array("f", positions)
    mesh.normals = array("f", normals)
    mesh.indices = array("I", indices)
    mesh.face_classes = bytes(classes)
    mesh.vertex_classes = bytes(mesh.vertex_count)
    mesh.colors = bytes(colors)
    xs, ys, zs = positions[0::3], positions[1::3], positions[2::3]
    mesh.bounds = ((min(xs), min(ys), min(zs)), (max(xs), max(ys), max(zs)))
    textured = Mesh()
    textured.positions, textured.normals, textured.indices = mesh.positions, mesh.normals, mesh.indices
    textured.uvs = array("f", uvs)
    textured.face_classes = mesh.face_classes
    textured.face_keyframes = array("i", keyframes)
    textured.atlas_size = (atlas_size, atlas_size)
    textured.bounds = mesh.bounds
    return mesh, textured, atlas, world, rot


WARP_GRID = (20, 16)


def cmd_selftest(args):
    started = time.time()
    folder = os.path.join(OUT_ROOT, "_selftest")
    os.makedirs(folder, exist_ok=True)
    # The model has a hole in wall 0 and lacks the table; ARKit's mesh and the depth maps have both.
    mesh, textured, atlas, world, rot = synthetic_room(step=args.step, hole=True, table=False, ghost=True)
    full, _, _, _, _ = synthetic_room(step=args.step)
    print(f"synthetic room: {mesh.vertex_count:,} vertices, {mesh.face_count:,} triangles")
    files = {}
    files["mesh.bin"] = archive_bytes(mesh, textured)
    buf = io.BytesIO()
    atlas.save(buf, "JPEG", quality=90)
    files["atlas.jpg"] = buf.getvalue()
    files["scaffold.bin"] = archive_bytes(full, None)

    # Keyframes: ARKit-style camera-to-world (columns right, up, back, position), 1920x1440 intrinsics.
    width, height, focal = 1920, 1440, 1450.0
    intrinsics = [focal, 0, 0, 0, focal, 0, width / 2, height / 2, 1]
    keyframes, gains, aligned = [], [], []
    tex_pkg_atlas = atlas
    views = [(0, 0, None), (90, 10, None), (180, -15, None), (270, 35, None), (45, -50, None), (135, 20, None),
             (0, -35, (0.0, 1.6, 1.2)), (180, -35, (0.0, 1.6, -1.2))]  # the last two look down at the table
    for i, (look, pitch, at) in enumerate(views):
        yaw = math.radians(look)
        forward = rot(normalize((math.sin(yaw) * math.cos(math.radians(pitch)), math.sin(math.radians(pitch)),
                                 -math.cos(yaw) * math.cos(math.radians(pitch)))))
        right = normalize(cross(forward, (0.0, 1.0, 0.0)))
        up = cross(right, forward)
        eye = world(*at) if at else world(0.3 * math.cos(i), 1.4, 0.4 * math.sin(i))
        back = scale(forward, -1.0)
        transform = [*right, 0.0, *up, 0.0, *back, 0.0, *eye, 1.0]
        true_transform = transform
        if i == 5:  # tracking drifted: ARKit put photo 5 8 cm behind where it was taken; alignment fixed it
            true_transform = [*right, 0.0, *up, 0.0, *back, 0.0, *add(eye, scale(forward, 0.08)), 1.0]
        stem = f"kf_{i:04d}"
        keyframes.append({"id": i, "image": f"{stem}.heic", "depth": f"{stem}.dmap", "transform": transform,
                          "intrinsics": intrinsics, "width": width, "height": height,
                          "depthTransform": transform, "depthIntrinsics": [focal / 7.5, focal / 7.5, 128, 96],
                          "depthWidth": 256, "depthHeight": 192, "timestamp": 100.0 + 2 * i,
                          "motionBlur": 0.5 * i})
        cam = Camera.from_keyframe(true_transform, intrinsics, (width, height), (1024, 768))
        photo = render(textured, cam, atlas=tex_pkg_atlas, cull=True, background=(20, 20, 20))
        buf = io.BytesIO()
        photo.save(buf, "JPEG", quality=85)
        files[f"photos/{stem}.jpg"] = buf.getvalue()
        # LiDAR depth of the full room (with the table), high confidence.
        zbuf = depth_buffer(full, depth_camera(keyframes[-1], true_transform))
        depth = array("H", [(2 << 14) | int(z * 1000) if 0.1 < z < 16 else 0 for z in zbuf.getdata()])
        if sys.byteorder != "little":
            depth.byteswap()
        compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
        files[f"depth/{stem}.dmap".replace(".dmap", ".depth")] = compressor.compress(depth.tobytes()) + compressor.flush()
        gains.append({"id": i, "rgb": [1.0 + 0.05 * i, 1.0, 0.95]})
        aligned.append({"id": i, "transform": true_transform, "shiftMM": 80.0 if i == 5 else 3.0 * i,
                        "angleDegrees": 0.1 * i, "photoShiftMM": 2.0 * i, "photoAngleDegrees": 0.05 * i})
        if i == 2:  # bent by photo alignment: a uniform 60 px (full photo) shift to the right
            aligned[-1]["warp"] = [60.0, 0.0] * (WARP_GRID[0] * WARP_GRID[1])
    files["capture.json"] = json.dumps({"version": 1, "keyframes": keyframes}).encode()
    frames = []
    for i in range(240):
        angle = 2 * math.pi * i / 240
        eye = world(0.8 * math.cos(angle), 1.35 + 0.1 * math.sin(3 * angle), 1.2 * math.sin(angle))
        forward = normalize((math.cos(angle + 1.6), -0.2, math.sin(angle + 1.6)))
        right = normalize(cross(forward, (0.0, 1.0, 0.0)))
        up = cross(right, forward)
        frames.append({"t": 100.0 + i * 0.1 + (3.0 if i > 120 else 0.0),
                       "transform": [*right, 0.0, *up, 0.0, *scale(forward, -1.0), 0.0, *eye, 1.0]})
    files["depth_frames.json"] = json.dumps(frames).encode()
    files["processing.json"] = json.dumps({
        "version": 1, "date": "2026-12-18T12:00:00Z", "meshDetail": "fine", "alignFrames": True,
        "seconds": {"align": 4.2, "mesh": 30.5, "photos": 6.3, "colors": 3.1, "texture": 12.0, "total": 56.3},
        "alignment": {"alignedKeyframes": 6, "alignedDepthFrames": 230, "medianShiftMM": 6.5,
                      "errorBeforeMM": 14.2, "errorAfterMM": 6.1, "keyframes": aligned,
                      "depthShiftsMM": [2.0 + (i % 17) for i in range(240)] + ["nan"],
                      "matchedFromNeighbors": 2, "placedFromNeighbors": 1, "droppedKeyframes": [],
                      "droppedDepthFrames": [3, 4]},
        "fusion": {"voxelSize": 0.01, "truncation": 0.04, "blocks": 30000, "depthFrames": 240,
                   "priorNormalSign": 1, "extractedTriangles": 800000, "afterCleanupTriangles": 790000,
                   "finalTriangles": mesh.face_count},
        "photoAlignment": {"photos": len(views), "moved": 7, "reverted": 1, "points": 52000,
                           "observations": 310000, "medianShiftMM": 12.5, "medianAngleDegrees": 0.35,
                           "errorBefore": 21.4, "errorAfter": 11.2, "errorRigid": 13.9, "warped": 6, "unbent": 1,
                           "medianWarpPixels": 24.0, "largestWarpPixels": 60.0, "warpColumns": WARP_GRID[0],
                           "warpRows": WARP_GRID[1]},
        "gains": gains, "notes": ["Synthetic package for the self-test."]}).encode()
    files["report.json"] = json.dumps({
        "format": 1, "created": "2026-12-18T12:00:00Z", "name": "Self-test",
        "app": {"version": "1.0", "build": "1", "commit": "selftest", "device": "PC", "system": "-"},
        "currentSettings": {"meshDetail": "fine"}, "vertices": mesh.vertex_count, "triangles": mesh.face_count,
        "boundsMin": list(mesh.bounds[0]), "boundsMax": list(mesh.bounds[1]), "hasPhotoColors": True,
        "surfaceTypes": {SURFACES[c]: mesh.face_classes.count(bytes([c])) for c in range(8)
                         if mesh.face_classes.count(bytes([c]))},
        "textured": {"vertices": textured.vertex_count, "triangles": textured.face_count, "atlasWidth": 1024,
                     "atlasHeight": 1024, "atlasBytes": len(files["atlas.jpg"]),
                     "facesWithPhoto": sum(1 for v in textured.face_keyframes if v >= 0),
                     "facesWithoutPhoto": sum(1 for v in textured.face_keyframes if v < 0), "photosUsed": 6},
        "notes": ["Synthetic package for the self-test."],
        "capture": {"keyframes": len(views), "depthFrames": 240, "bytes": 123456789, "photos": len(views),
                    "depthMaps": len(views), "hasProcessingReport": True},
        "files": sorted(files)}).encode()

    path = os.path.join(folder, "RoomScan-selftest-debug.zip")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in files.items():
            z.writestr("RoomScan-selftest-debug/" + name, data)
    print(f"wrote {path}")

    pkg = Package(path)
    base, tex = pkg.models()
    assert base.face_count == mesh.face_count and tex.face_keyframes is not None, "archive round trip"
    room = Room(base)
    assert abs(((room.yaw_degrees - 20 + 45) % 90) - 45) < 1.0, f"room yaw {room.yaw_degrees:.1f}"
    assert abs(room.size1 * room.size2 - 12.0) < 0.6, f"room size {room.size1:.2f} x {room.size2:.2f}"
    shown = io.StringIO()
    with contextlib.redirect_stdout(shown):
        cmd_info(pkg, args)
    text = shown.getvalue()
    print(text, end="")
    assert "lined up with each other by what they show: 7 of 8 moved" in text, "photo alignment line"
    assert "21.4 -> 11.2 gray levels" in text, "photo alignment difference"
    assert "6 photos bent by a warp grid (20 x 16 points)" in text and "13.9 (poses) -> 11.2 (bent)" in text, \
        "bending line"
    # The warp grid: keyframe 2's photo as the texture samples it is the photo moved 60 px (full) to the left.
    k2 = pkg.keyframe(2)
    assert k2["warpGrid"] == WARP_GRID and len(k2["warp"]) == 2 * WARP_GRID[0] * WARP_GRID[1], "warp grid"
    photo2 = pkg.photo(k2)
    du, dv = warp_offset(k2, 300.0, 200.0, photo2.size)
    assert abs(du - 60.0 * photo2.size[0] / 1920) < 1e-6 and dv == 0.0, f"warp offset {du}, {dv}"
    bent = warp_photo(photo2, k2)
    shift = round(du)
    row = 300
    moved = [bent.getpixel((x, row)) for x in range(100, 700)]
    expected = [photo2.getpixel((x + shift, row)) for x in range(100, 700)]
    mismatch = sum(abs(a - b) for pa, pb in zip(moved, expected) for a, b in zip(pa, pb)) / (len(moved) * 3)
    assert mismatch < 6, f"bent photo differs from the shifted photo by {mismatch:.1f}"
    assert "#7 14 mm/0.35 deg" in text, "largest photo-alignment moves"
    assert "photos 6.3" in text, "photo alignment seconds"
    assert "not to each other" not in text, "photo alignment warning on a package that has it"
    k3 = pkg.keyframe(3)
    assert k3["photoShiftMM"] == 6.0 and abs(k3["photoAngleDegrees"] - 0.15) < 1e-9, "per-photo photo alignment"
    # Inside-out: the sheet behind wall 3 faces away from every camera, nothing else does.
    faces, area, _ = back_facing(pkg, "model")
    assert abs(area - GHOST[3] * GHOST[4]) < 0.05, f"inside-out area {area:.2f} m2"
    centre = [0.0, 0.0, 0.0]
    for f in faces:
        for corner in range(3):
            v = base.indices[3 * f + corner]
            for axis in range(3):
                centre[axis] += base.positions[3 * v + axis] / (3 * len(faces))
    ghost_centre = world(1.5 + GHOST[0], GHOST[1] + GHOST[4] / 2, GHOST[2] - GHOST[3] / 2)
    assert length(sub(tuple(centre), ghost_centre)) < 0.1, f"inside-out faces at {centre}, sheet at {ghost_centre}"
    assert back_facing(pkg, "arkit")[1] < 0.01, "ARKit's mesh has no inside-out faces"
    images = cmd_render(pkg, argparse.Namespace(size=args.size, views="all", mode=",".join(MODES)))
    images += cmd_photo(pkg, argparse.Namespace(ids=[0, 2, 3]))
    images += cmd_path(pkg, argparse.Namespace(size=args.size))
    for image in images:
        img = Image.open(image).convert("RGB")
        small = img.resize((160, 120))
        missing = sum(1 for p in small.getdata() if p == MISSING) / (160 * 120)
        if "plan" not in image and "path" not in image and missing > 0.5:
            raise AssertionError(f"{image}: {missing:.0%} empty")
    # The photo was rendered from the keyframe's camera, so the model seen from there must match it.
    photo = pkg.photo(pkg.keyframe(0))
    cam = Camera.from_keyframe(pkg.keyframe(0)["transform"], pkg.keyframe(0)["intrinsics"], (1920, 1440), photo.size)
    model = render(tex, cam, atlas=pkg.atlas(), cull=True, background=(20, 20, 20))
    diff = sum(abs(a - b) for pa, pb in zip(photo.resize((128, 96)).getdata(), model.resize((128, 96)).getdata())
               for a, b in zip(pa, pb)) / (128 * 96 * 3)
    assert diff < 12, f"keyframe re-render differs by {diff:.1f}"

    # missing: the hole is one open-edge loop of 2 m, the table is surface the depth maps saw in front of
    # the model (the floor under it), and ARKit's mesh has both (0.6 + 0.25 m2).
    found = cmd_missing(pkg, argparse.Namespace(views="iso1", size=args.size, step=2, every=1, confidence=1,
                                                max_depth=5.0, min_views=2, top=5, jobs=1))
    hole_center = world(0.0, (HOLE[2] + HOLE[3]) / 2, -2.0)
    holes = [loop for loop in found["loops"] if 1.6 < loop["perimeter"] < 2.4
             and length(sub(loop["center"], hole_center)) < 0.15]
    assert len(holes) == 1, f"hole loops: {[(round(l['perimeter'], 2), l['center']) for l in found['loops'][:5]]}"
    table_center = world(0.0, 0.75, 0.0)
    tables = [piece for piece in found["missing"] if length(sub(piece["center"], table_center)) < 0.35]
    assert tables and tables[0]["front"], f"table not found: {found['missing'][:5]}"
    assert 0.55 < found["arkit_missing_area"] < 1.25, f"ARKit-only area {found['arkit_missing_area']:.2f} m2"
    images += [os.path.join(pkg.out, "missing_iso1.png")]

    # poses: photo 5 lies 8 cm off at its raw pose and fits after alignment; the others fit at both.
    _, raw5, aligned5 = pose_fit((pkg.path, 5, 4))
    assert raw5 and raw5[1] > 30 and aligned5 and aligned5[1] < 5, f"photo 5 fit: raw {raw5}, aligned {aligned5}"
    fit = cmd_poses(pkg, argparse.Namespace(step=4, every=1, all=True, jobs=1))
    assert fit["aligned"] < 5 and fit["raw"] < 5, f"pose fit {fit}"
    print(f"selftest passed: {len(images)} images in {time.time() - started:.0f} s (mean photo diff {diff:.1f})")


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub_parsers = parser.add_subparsers(dest="command", required=True)
    p = sub_parsers.add_parser("info", help="summary and warnings")
    p.add_argument("package")
    p = sub_parsers.add_parser("render", help="images of the model")
    p.add_argument("package")
    p.add_argument("--mode", default="texture,plain",
                   help=f"comma-separated: {', '.join(MODES)} (default texture,plain)")
    p.add_argument("--views", default="all", help="all, iso, walls, plan, iso1..iso4, wall1..wall4 (comma-separated)")
    p.add_argument("--size", default="1280x960")
    p = sub_parsers.add_parser("photo", help="one keyframe against the model")
    p.add_argument("package")
    p.add_argument("ids", type=int, nargs="+")
    p = sub_parsers.add_parser("path", help="camera path on the plan")
    p.add_argument("package")
    p.add_argument("--size", default="1280x960")
    p = sub_parsers.add_parser("missing", help="surface ARKit or the depth maps saw that the model lacks; holes")
    p.add_argument("package")
    p.add_argument("--views", default="all", help="images: all, none, iso, walls, plan, iso1..4, wall1..4")
    p.add_argument("--size", default="1280x960")
    p.add_argument("--step", type=int, default=2, help="use every n-th depth pixel in x and y (default 2)")
    p.add_argument("--every", type=int, default=1, help="use every n-th keyframe (default all)")
    p.add_argument("--confidence", type=int, default=1, help="lowest LiDAR confidence used, 0-2 (fusion: 1)")
    p.add_argument("--max-depth", type=float, default=5.0, help="farthest depth used in meters (fusion: 5)")
    p.add_argument("--min-views", type=int, default=2, help="photos that must see a missing spot (default 2)")
    p.add_argument("--top", type=int, default=12, help="how many pieces and holes to list")
    p.add_argument("--jobs", type=int, default=0, help="worker processes (default: all cores)")
    p = sub_parsers.add_parser("poses", help="tracking quality: photo depth against ARKit's mesh, raw and aligned")
    p.add_argument("package")
    p.add_argument("--step", type=int, default=4, help="use every n-th depth pixel in x and y (default 4)")
    p.add_argument("--every", type=int, default=1, help="use every n-th keyframe (default all)")
    p.add_argument("--all", action="store_true", help="list every photo, not only those far off")
    p.add_argument("--jobs", type=int, default=0, help="worker processes (default: all cores)")
    p = sub_parsers.add_parser("selftest", help="check the tool on a synthetic package")
    p.add_argument("--size", default="640x480")
    p.add_argument("--step", type=float, default=0.05, help="grid step of the synthetic room in meters")
    args = parser.parse_args()
    if args.command == "selftest":
        cmd_selftest(args)
        return
    pkg = Package(args.package)
    {"info": cmd_info, "render": cmd_render, "photo": cmd_photo, "path": cmd_path,
     "missing": cmd_missing, "poses": cmd_poses}[args.command](pkg, args)


if __name__ == "__main__":
    main()
