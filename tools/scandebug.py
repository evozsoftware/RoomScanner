#!/usr/bin/env python3
"""Look into a Room Scanner debug package (Export > Make debug package) on a PC.

Needs Python 3.9+ and Pillow. Commands:

  info     PACKAGE              build, settings, notes, timings, alignment, fusion, photos, warnings
  render   PACKAGE [options]    images of the model: dollhouse (iso1-4), plan, walls from inside (wall1-4)
  photo    PACKAGE ID [ID ...]  one keyframe: its photo, the model seen from its camera, both blended,
                                its depth map, and where the texture uses it
  path     PACKAGE              plan with the camera path and where every photo was taken
  selftest                      builds a synthetic package and runs every command on it

PACKAGE is the debug zip or its unzipped folder. Images go to debug/out/<package name>/.
The renderer is pure Python (z-sorted triangles drawn with Pillow, then textured per pixel), so a
view of a few hundred thousand triangles takes several seconds.
"""

import argparse
import colorsys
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
MODES = ["texture", "plain", "photo", "surface", "patches", "arkit"]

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
            for k in (processing.get("alignment") or {}).get("keyframes", []):
                aligned[k["id"]] = k
            for k in frames:
                a = aligned.get(k["id"])
                k["aligned"] = a["transform"] if a else None
                k["shiftMM"] = num(a["shiftMM"]) if a else None
                k["angleDegrees"] = num(a["angleDegrees"]) if a else None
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
            shifts = [num(v, 0.0) for v in a.get("depthShiftsMM", [])]
            if shifts:
                print(f"  depth-frame shifts mm: median {percentile(shifts, 50):.1f}, 90% {percentile(shifts, 90):.1f}, "
                      f"max {max(shifts):.1f}")
            moved = sorted(a.get("keyframes", []), key=lambda k: -num(k["shiftMM"], 0.0))[:5]
            if moved:
                print("  largest photo shifts: " + ", ".join(
                    f"#{k['id']} {num(k['shiftMM']):.0f} mm/{num(k['angleDegrees']):.1f} deg" for k in moved))
            if num(a["errorAfterMM"], 0.0) > num(a["errorBeforeMM"], 0.0):
                warnings.append("Alignment increased the distance to ARKit's mesh.")
        fu = p.get("fusion")
        if fu:
            print(f"  fusion    voxel {num(fu['voxelSize']) * 100:.0f} cm, truncation {num(fu['truncation']) * 100:.0f} cm, "
                  f"{fu['blocks']:,} blocks, {fu['depthFrames']} frames, prior sign {num(fu['priorNormalSign']):+.0f}; "
                  f"triangles {fu['extractedTriangles']:,} extracted -> {fu['afterCleanupTriangles']:,} after cleanup "
                  f"-> {fu['finalTriangles']:,} final")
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
        print(f"Photos    {len(keyframes)} ({', '.join(sizes)}) over {span:.0f} s; motion blur px median "
              f"{percentile(blur, 50):.1f}, max {max(blur):.1f}")
        print(f"  camera pitch deg (up +): min {min(pitches):.0f}, median {percentile(pitches, 50):.0f}, "
              f"max {max(pitches):.0f}; up > 25: {sum(1 for v in pitches if v > 25)}, "
              f"down < -25: {sum(1 for v in pitches if v < -25)}")
        if max(pitches) < 25:
            warnings.append("No photo looked up more than 25 degrees: the tops of the walls and the ceiling are "
                            "barely photographed.")
        worst = sorted(keyframes, key=lambda k: -num(k.get("motionBlur"), 0.0))[:5]
        print("  most blurred: " + ", ".join(f"#{k['id']} {num(k['motionBlur']):.1f}px" for k in worst))
    frames = pkg.depth_frames()
    if frames:
        times = [f["t"] for f in frames]
        gaps = [b - a for a, b in zip(times, times[1:]) if b - a > 0.6]
        positions = [(f["transform"][12], f["transform"][13], f["transform"][14]) for f in frames]
        walked = sum(length(sub(b, a)) for a, b in zip(positions, positions[1:]))
        pitches = [math.degrees(math.asin(max(-1.0, min(1.0, -f["transform"][9])))) for f in frames]
        heights = [p[1] for p in positions]
        print(f"Depth     {len(frames)} frames over {times[-1] - times[0]:.0f} s, path {walked:.1f} m, camera height "
              f"{min(heights):.2f}-{max(heights):.2f} m; pitch min {min(pitches):.0f}, max {max(pitches):.0f} deg; "
              f"{len(gaps)} gaps > 0.6 s ({sum(gaps):.0f} s, pauses or lost tracking)")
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
    print("Warnings" if warnings else "Warnings  none")
    for w in warnings:
        print(f"  ! {w}")


# --------------------------------------------------------------------------------------------------
# Helpers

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


def synthetic_room(step=0.05):
    """A 3 x 4 x 2.5 m room turned by 20 degrees, with a table; every surface has its own atlas tile."""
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


def cmd_selftest(args):
    started = time.time()
    folder = os.path.join(OUT_ROOT, "_selftest")
    os.makedirs(folder, exist_ok=True)
    mesh, textured, atlas, world, rot = synthetic_room(step=args.step)
    print(f"synthetic room: {mesh.vertex_count:,} vertices, {mesh.face_count:,} triangles")
    files = {}
    files["mesh.bin"] = archive_bytes(mesh, textured)
    buf = io.BytesIO()
    atlas.save(buf, "JPEG", quality=90)
    files["atlas.jpg"] = buf.getvalue()
    files["scaffold.bin"] = archive_bytes(mesh, None)

    # Keyframes: ARKit-style camera-to-world (columns right, up, back, position), 1920x1440 intrinsics.
    width, height, focal = 1920, 1440, 1450.0
    intrinsics = [focal, 0, 0, 0, focal, 0, width / 2, height / 2, 1]
    keyframes, gains, aligned = [], [], []
    tex_pkg_atlas = atlas
    for i, (look, pitch) in enumerate(((0, 0), (90, 10), (180, -15), (270, 35), (45, -50), (135, 20))):
        yaw = math.radians(look)
        forward = rot(normalize((math.sin(yaw) * math.cos(math.radians(pitch)), math.sin(math.radians(pitch)),
                                 -math.cos(yaw) * math.cos(math.radians(pitch)))))
        right = normalize(cross(forward, (0.0, 1.0, 0.0)))
        up = cross(right, forward)
        eye = world(0.3 * math.cos(i), 1.4, 0.4 * math.sin(i))
        back = scale(forward, -1.0)
        transform = [*right, 0.0, *up, 0.0, *back, 0.0, *eye, 1.0]
        stem = f"kf_{i:04d}"
        keyframes.append({"id": i, "image": f"{stem}.heic", "depth": f"{stem}.dmap", "transform": transform,
                          "intrinsics": intrinsics, "width": width, "height": height,
                          "depthTransform": transform, "depthIntrinsics": [focal / 7.5, focal / 7.5, 128, 96],
                          "depthWidth": 256, "depthHeight": 192, "timestamp": 100.0 + 2 * i,
                          "motionBlur": 0.5 * i})
        cam = Camera.from_keyframe(transform, intrinsics, (width, height), (1024, 768))
        photo = render(textured, cam, atlas=tex_pkg_atlas, cull=True, background=(20, 20, 20))
        buf = io.BytesIO()
        photo.save(buf, "JPEG", quality=85)
        files[f"photos/{stem}.jpg"] = buf.getvalue()
        depth = array("H", [(2 << 14) | (1500 + (x * 7 + y * 3) % 2500) for y in range(192) for x in range(256)])
        compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
        files[f"depth/{stem}.dmap".replace(".dmap", ".depth")] = compressor.compress(depth.tobytes()) + compressor.flush()
        gains.append({"id": i, "rgb": [1.0 + 0.05 * i, 1.0, 0.95]})
        aligned.append({"id": i, "transform": transform, "shiftMM": 3.0 * i, "angleDegrees": 0.1 * i})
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
        "seconds": {"align": 4.2, "mesh": 30.5, "colors": 3.1, "texture": 12.0, "total": 50.0},
        "alignment": {"alignedKeyframes": 6, "alignedDepthFrames": 230, "medianShiftMM": 6.5,
                      "errorBeforeMM": 14.2, "errorAfterMM": 6.1, "keyframes": aligned,
                      "depthShiftsMM": [2.0 + (i % 17) for i in range(240)] + ["nan"]},
        "fusion": {"voxelSize": 0.01, "truncation": 0.04, "blocks": 30000, "depthFrames": 240,
                   "priorNormalSign": 1, "extractedTriangles": 800000, "afterCleanupTriangles": 790000,
                   "finalTriangles": mesh.face_count},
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
        "capture": {"keyframes": 6, "depthFrames": 240, "bytes": 123456789, "photos": 6, "depthMaps": 6,
                    "hasProcessingReport": True},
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
    cmd_info(pkg, args)
    images = cmd_render(pkg, argparse.Namespace(size=args.size, views="all", mode=",".join(MODES)))
    images += cmd_photo(pkg, argparse.Namespace(ids=[0, 3]))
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
    p = sub_parsers.add_parser("selftest", help="check the tool on a synthetic package")
    p.add_argument("--size", default="640x480")
    p.add_argument("--step", type=float, default=0.05, help="grid step of the synthetic room in meters")
    args = parser.parse_args()
    if args.command == "selftest":
        cmd_selftest(args)
        return
    pkg = Package(args.package)
    {"info": cmd_info, "render": cmd_render, "photo": cmd_photo, "path": cmd_path}[args.command](pkg, args)


if __name__ == "__main__":
    main()
