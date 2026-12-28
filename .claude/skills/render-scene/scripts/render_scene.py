#!/usr/bin/env python3
"""Render a GuideME-style <GameScene> file to a PNG.

    render_scene.py render SCENE.mdx [-o OUT.png]
    render_scene.py find REGEX            search textures in packs and mod jars
    render_scene.py show TEXTURE... -o OUT.png    contact sheet, to look at them

The Minecraft instance comes from --instance or $MC_INSTANCE (the folder that
contains mods/ and resourcepacks/). Textures are looked up in the resource packs
first and in the mod jars second. Block shapes and textures are described in
blocks.json next to this script's folder. Needs pillow and numpy.
"""
import argparse
import io
import json
import math
import os
import random
import re
import sys
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

CATALOG = Path(__file__).resolve().parent.parent / "blocks.json"
SCALE = 2  # supersampling

# Minecraft directions: +x east, +y up, +z south.
DIRS = {"down": (0, -1, 0), "up": (0, 1, 0), "north": (0, 0, -1),
        "south": (0, 0, 1), "west": (-1, 0, 0), "east": (1, 0, 0)}
SHADE = {"up": 1.0, "down": 0.5, "north": 0.8, "south": 0.8, "west": 0.6,
         "east": 0.6}


def fail(message):
    sys.exit(f"error: {message}")


# ---------------------------------------------------------------- textures --

class Textures:
    """Looks textures up in resource packs, then in mod jars."""

    def __init__(self, instance, packs):
        self.sources = []  # (label, zip or folder, {path: real name})
        for pack in packs or self.enabled_packs(instance):
            self.add("pack", Path(pack))
        if not self.sources:
            print("warning: no resource pack in use, only mod textures",
                  file=sys.stderr)
        jars = sorted((instance / "mods").rglob("*.jar"))
        if not jars:
            fail(f"no mod jars in {instance / 'mods'}")
        for jar in jars:
            self.add("mod", jar)
        self.cache = {}
        self.used = {}

    @staticmethod
    def enabled_packs(instance):
        options = instance / "options.txt"
        if not options.exists():
            return []
        match = re.search(r"^resourcePacks:(\[.*\])$",
                          options.read_text("utf8", "replace"), re.M)
        names = json.loads(match.group(1)) if match else []
        # The last pack in options.txt has the highest priority.
        paths = [instance / "resourcepacks" / name for name in reversed(names)]
        return [path for path in paths if path.exists()]

    def add(self, kind, path):
        if path.is_dir():
            names = {p.relative_to(path).as_posix(): p
                     for p in path.rglob("*.png")}
            self.sources.append((f"{kind} {path.name}", None, names))
        elif path.exists():
            try:
                archive = zipfile.ZipFile(path)
            except zipfile.BadZipFile:
                return
            names = {n: n for n in archive.namelist() if n.endswith(".png")}
            self.sources.append((f"{kind} {path.name}", archive, names))
        else:
            fail(f"resource pack not found: {path}")

    @staticmethod
    def path(texture):
        domain, _, name = texture.partition(":")
        return f"assets/{domain}/textures/{name}.png"

    def read(self, archive, real):
        data = archive.read(real) if archive else Path(real).read_bytes()
        return Image.open(io.BytesIO(data)).convert("RGBA")

    def get(self, texture):
        if texture in self.cache:
            return self.cache[texture]
        path = self.path(texture)
        for label, archive, names in self.sources:
            if path in names:
                image = self.read(archive, names[path])
                # Animated textures are a vertical strip, use the first frame.
                if image.height > image.width:
                    image = image.crop((0, 0, image.width, image.width))
                self.used[texture] = label
                self.cache[texture] = image
                return image
        return None

    def find(self, pattern):
        regex = re.compile(pattern, re.I)
        found = {}
        for label, _, names in self.sources:
            for name in names:
                match = re.match(r"assets/([^/]+)/textures/(.+)\.png$", name)
                if match:
                    texture = f"{match.group(1)}:{match.group(2)}"
                    if regex.search(texture):
                        found.setdefault(texture, []).append(label)
        return found


def face_image(textures, layers, where):
    """Stacks the layers of one face, bottom first, into a single image."""
    images = []
    for layer in layers if isinstance(layers, list) else [layers]:
        if isinstance(layer, str):
            layer = {"texture": layer}
        image = textures.get(layer["texture"])
        if image is None:
            if layer.get("optional"):
                continue
            fail(f"{where}: texture {layer['texture']} is in no resource pack "
                 "or mod jar. Use the 'find' command to look for it.")
        if "tint" in layer:
            tint = [int(layer["tint"].lstrip("#")[i:i + 2], 16)
                    for i in (0, 2, 4)]
            pixels = np.asarray(image).astype(float)
            pixels[..., :3] *= np.array(tint) / 255
            image = Image.fromarray(pixels.round().astype("uint8"), "RGBA")
        images.append(image)
    size = max(image.width for image in images)
    result = Image.new("RGBA", (size, size))
    for image in images:
        # Packs mix resolutions, so bring every layer to the largest one.
        result.alpha_composite(image.resize((size, size), Image.NEAREST))
    return np.asarray(result).astype(float)


# ---------------------------------------------------------------- geometry --

def rotation(front, facing):
    """Matrix that turns direction `front` into direction `facing`."""
    a, b = np.array(DIRS[front]), np.array(DIRS[facing])
    if (a == b).all():
        return np.eye(3)
    if (a == -b).all():
        axis = np.array(DIRS["up"] if a[1] == 0 else DIRS["east"])
        return 2 * np.outer(axis, axis) - np.eye(3)
    v = np.cross(a, b)
    skew = np.array([[0, -v[2], v[1]], [v[2], 0, -v[0]], [-v[1], v[0], 0]])
    return np.eye(3) + skew + skew @ skew


def direction_name(vector):
    vector = tuple(int(round(v)) for v in vector)
    return next(name for name, d in DIRS.items() if d == vector)


def pick(faces, name):
    for key in (name, "side" if name not in ("up", "down") else "ends", "all"):
        if key in faces:
            return faces[key]
    return None


def face_quad(low, high, name):
    """Corners and texture coordinates, following 1.7.10's RenderBlocks."""
    (x0, y0, z0), (x1, y1, z1) = low, high
    corners = {
        "up": [(x0, y1, z0), (x1, y1, z0), (x1, y1, z1), (x0, y1, z1)],
        "down": [(x0, y0, z0), (x1, y0, z0), (x1, y0, z1), (x0, y0, z1)],
        "north": [(x1, y1, z0), (x0, y1, z0), (x0, y0, z0), (x1, y0, z0)],
        "south": [(x0, y1, z1), (x1, y1, z1), (x1, y0, z1), (x0, y0, z1)],
        "west": [(x0, y1, z0), (x0, y1, z1), (x0, y0, z1), (x0, y0, z0)],
        "east": [(x1, y1, z1), (x1, y1, z0), (x1, y0, z0), (x1, y0, z1)],
    }[name]
    uv = {
        "up": lambda x, y, z: (x, z), "down": lambda x, y, z: (x, z),
        "north": lambda x, y, z: (1 - x, 1 - y),
        "south": lambda x, y, z: (x, 1 - y),
        "west": lambda x, y, z: (z, 1 - y),
        "east": lambda x, y, z: (1 - z, 1 - y),
    }[name]
    return np.array(corners, float), np.array([uv(*c) for c in corners], float)


class Scene:
    def __init__(self, path, catalog):
        text = path.read_text("utf8")
        match = re.search(r"<GameScene\b.*?</GameScene>", text, re.S)
        if not match:
            fail(f"{path} has no <GameScene> element")
        # MDX allows zoom={4}, XML wants quotes.
        source = re.sub(r"=\{([^{}]*)\}", r'="\1"', match.group(0))
        source = re.sub(r"\{/\*.*?\*/\}", "", source, flags=re.S)
        try:
            root = ET.fromstring(source.replace(" p:", " p-"))
        except ET.ParseError as error:
            fail(f"{path}: {error}")
        self.zoom = float(root.get("zoom", 4))
        self.background = root.get("background", "#414858")
        camera = root.find("IsometricCamera")
        camera = camera.attrib if camera is not None else {}
        self.yaw = float(camera.get("yaw", 225))
        self.pitch = float(camera.get("pitch", 30))
        self.blocks, self.labels = [], []
        for tag in root:
            position = tuple(int(tag.get(axis, 0)) for axis in "xyz")
            if tag.tag == "Block":
                key = tag.get("id")
                if key not in catalog:
                    fail(f"block {key} is not in {CATALOG.name}")
                self.blocks.append((key, position, tag.attrib))
            elif tag.tag == "BlockAnnotation":
                label = " ".join("".join(tag.itertext()).split())
                self.labels.append((position, label,
                                    tag.get("color", "#ffffff"),
                                    tag.get("side")))
            elif tag.tag != "IsometricCamera":
                fail(f"<{tag.tag}> is not supported by this renderer")
        self.catalog = catalog

    def boxes(self):
        """Yields (block key, position, box, matrix) for the whole scene."""
        cells = {}
        for key, position, _ in self.blocks:
            cells.setdefault(position, []).append(self.catalog[key])
        for key, position, attributes in self.blocks:
            block = self.catalog[key]
            front = block.get("front", "north")
            facing = attributes.get("p-facing", front)
            matrix = rotation(front, facing)
            for box in block.get("boxes", []):
                yield key, position, box, matrix
            if "arm" not in block:
                continue
            network = set(block["network"])
            for name, delta in DIRS.items():
                near = cells.get(tuple(np.add(position, delta)), [])
                joined = [b for b in near if network & set(b.get("network", []))]
                forced = name in attributes.get("connect", "").split()
                if joined or forced:
                    turn = rotation("north", name)
                    yield key, position, block["arm"], turn
                    if "plug" in block and joined \
                            and not any("arm" in b for b in joined):
                        yield key, position, block["plug"], turn

    def faces(self, textures):
        cache = {}
        for key, position, box, matrix in self.boxes():
            low, high = (np.array(box[k], float) / 16 - 0.5
                         for k in ("from", "to"))
            turned = np.array([matrix @ low, matrix @ high])
            # Rounding keeps faces of neighboring boxes exactly flush.
            low = np.round(turned.min(0) + 0.5, 6)
            high = np.round(turned.max(0) + 0.5, 6)
            for local, vector in DIRS.items():
                layers = pick(box["faces"], local)
                if layers is None:
                    continue
                cache_key = json.dumps(layers)
                if cache_key not in cache:
                    cache[cache_key] = face_image(textures, layers, key)
                name = direction_name(matrix @ np.array(vector))
                corners, uv = face_quad(low, high, name)
                yield (corners + np.array(position), uv, name, cache[cache_key],
                       position)


# --------------------------------------------------------------- rendering --

def render(scene, textures):
    yaw, pitch = math.radians(scene.yaw), math.radians(scene.pitch)
    turn_y = np.array([[math.cos(yaw), 0, math.sin(yaw)], [0, 1, 0],
                       [-math.sin(yaw), 0, math.cos(yaw)]])
    turn_x = np.array([[1, 0, 0], [0, math.cos(pitch), -math.sin(pitch)],
                       [0, math.sin(pitch), math.cos(pitch)]])
    unit = 16 * scene.zoom * SCALE
    view = np.diag([unit, -unit, unit]) @ turn_x @ turn_y

    faces = [(corners @ view.T, uv, name, image, position)
             for corners, uv, name, image, position in scene.faces(textures)
             if (view @ np.array(DIRS[name]))[2] > 1e-6]
    if not faces:
        fail("the scene is empty")
    points = np.concatenate([f[0] for f in faces])
    origin = np.floor(points.min(0)[:2])
    size = np.ceil(points.max(0)[:2] - origin).astype(int) + 1
    color = np.zeros((size[1], size[0], 4))
    depth = np.full((size[1], size[0]), -np.inf)

    # Which block is visible at each pixel, so that labels can avoid the rest.
    cells = {f[4]: i + 1 for i, f in enumerate(faces)}
    owner = np.zeros((size[1], size[0]), int)

    translucent = []
    for corners, uv, name, image, position in faces:
        corners = corners - np.array([*origin, 0])
        translucent += draw(color, depth, owner, corners, uv, SHADE[name],
                            image, cells[position])
    # Blend see-through pixels last, far to near.
    for _, xs, ys, zs, texels in sorted(translucent, key=lambda t: t[0]):
        for x, y, at, texel in zip(xs, ys, zs, texels):
            if at >= depth[y, x] - 1e-3:
                alpha = texel[3] / 255
                below = color[y, x]
                total = alpha + below[3] / 255 * (1 - alpha)
                below[:3] = (texel[:3] * alpha + below[:3] * below[3] / 255
                             * (1 - alpha)) / total
                below[3] = total * 255
    picture = Image.fromarray(color.round().clip(0, 255).astype("uint8"),
                              "RGBA")

    def face_centers(position):
        """Centers of the block's faces that the camera can see."""
        middle = np.array(position) + 0.5
        spots = [middle + np.array(DIRS[name]) / 2 for name in DIRS
                 if (view @ np.array(DIRS[name]))[2] > 1e-6]
        return [((view @ spot)[:2] - origin) / SCALE for spot in spots]

    picture = picture.resize((size[0] // SCALE, size[1] // SCALE), Image.BOX)
    owner = owner[:picture.height * SCALE:SCALE, :picture.width * SCALE:SCALE]
    return annotate(scene, picture, owner, cells, face_centers)


def draw(color, depth, owner, corners, uv, shade, image, cell):
    """Draws one face. Returns its see-through pixels for later blending."""
    start = corners[0]
    across, down = corners[1] - start, corners[3] - start
    det = across[0] * down[1] - across[1] * down[0]
    if abs(det) < 1e-9:
        return []
    x0, y0 = np.floor(corners.min(0)[:2]).astype(int).clip(0)
    x1, y1 = np.ceil(corners.max(0)[:2]).astype(int) + 1
    x1, y1 = min(x1, color.shape[1]), min(y1, color.shape[0])
    xs, ys = np.meshgrid(np.arange(x0, x1), np.arange(y0, y1))
    px, py = xs + 0.5 - start[0], ys + 0.5 - start[1]
    s = (px * down[1] - py * down[0]) / det
    t = (py * across[0] - px * across[1]) / det
    inside = (s >= 0) & (s < 1) & (t >= 0) & (t < 1)
    xs, ys, s, t = xs[inside], ys[inside], s[inside], t[inside]
    z = start[2] + s * across[2] + t * down[2]
    at = uv[0] + s[:, None] * (uv[1] - uv[0]) + t[:, None] * (uv[3] - uv[0])
    cells = np.floor(at * len(image) + 1e-6).astype(int).clip(0, len(image) - 1)
    texels = image[cells[:, 1], cells[:, 0]] * [shade, shade, shade, 1]
    solid = (texels[:, 3] >= 250) & (z > depth[ys, xs])
    color[ys[solid], xs[solid]] = texels[solid]
    depth[ys[solid], xs[solid]] = z[solid]
    owner[ys[solid], xs[solid]] = cell
    glass = (texels[:, 3] > 5) & (texels[:, 3] < 250)
    if not glass.any():
        return []
    empty = glass & (owner[ys, xs] == 0)
    owner[ys[empty], xs[empty]] = cell
    return [(z[glass].mean(), xs[glass], ys[glass], z[glass], texels[glass])]


def grow(mask, distance):
    """Widens the true area of a mask by `distance` pixels."""
    for _ in range(distance):
        tall = mask.copy()
        tall[1:] |= mask[:-1]
        tall[:-1] |= mask[1:]
        # Widening the result includes the diagonals, so the clearance is even.
        mask = tall.copy()
        mask[:, 1:] |= tall[:, :-1]
        mask[:, :-1] |= tall[:, 1:]
    return mask


def crosses(a, b, c, d):
    """Whether the segments a-b and c-d touch."""
    def turn(p, q, r):
        return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0])
    return turn(a, b, c) * turn(a, b, d) <= 0 \
        and turn(c, d, a) * turn(c, d, b) <= 0 \
        and max(min(a[0], b[0]), min(c[0], d[0])) \
        <= min(max(a[0], b[0]), max(c[0], d[0])) \
        and max(min(a[1], b[1]), min(c[1], d[1])) \
        <= min(max(a[1], b[1]), max(c[1], d[1]))


def routes(owner, cell, centers, side):
    """Possible lines for one label, best first, as (cost, side, dot, elbow).

    A line runs from a dot on the block to an elbow in empty space, then level
    to the label column. It may only cover empty space and its own block.
    """
    height, width = owner.shape
    blocked = grow((owner != 0) & (owner != cell), 6)
    own = owner == cell
    inner = own & ~grow(~own, 6)
    ys, xs = np.nonzero(inner if inner.any() else own)
    if not len(xs):
        return []
    dots = [(x, y) for x, y in zip(xs, ys) if x % 10 == 0 and y % 10 == 0]
    dots += [(int(x), int(y)) for x, y in centers
             if 0 <= x < width and 0 <= y < height and inner[int(y), int(x)]]
    dots = dots or [(int(xs[len(xs) // 2]), int(ys[len(ys) // 2]))]

    # Rows of the picture from which the edge can be reached unhindered.
    busy = blocked | own
    free = {"left": np.logical_and.accumulate(~busy, axis=1),
            "right": np.logical_and.accumulate(~busy[:, ::-1],
                                               axis=1)[:, ::-1]}
    ends = {}
    for way in [side] if side else ["left", "right"]:
        ey, ex = np.nonzero(free[way][::6, ::6])
        ends[way] = (ex * 6, ey * 6)

    found = []
    steps = np.linspace(0, 1, 100)
    for x, y in dots:
        off = min(math.dist((x, y), center) for center in centers)
        for way, (ex, ey) in ends.items():
            # A level line without an elbow is the nicest, if it is possible.
            ex = np.append(ex, 0 if way == "left" else width - 1)
            ey = np.append(ey, y)
            level = ex if way == "left" else width - ex
            cost = np.where(ey == y, np.abs(x - ex),
                            np.hypot(ex - x, ey - y) * 1.6 + 40)
            cost = cost + level + off * 3
            # Test only the cheapest elbows of each row, the rest never win.
            order = np.argsort(cost, kind="stable")
            order = order[np.sort(np.concatenate(
                [np.flatnonzero(ey[order] == v)[:6] for v in np.unique(ey)]))]
            ex, ey, cost = ex[order], ey[order], cost[order]
            px = (x + (ex - x)[:, None] * steps).round().astype(int)
            py = (y + (ey - y)[:, None] * steps).round().astype(int)
            clear = ~blocked[py, px].any(1)
            found += [(c, way, (int(x), int(y)), (tx, ty)) for c, tx, ty in
                      zip(cost[clear].tolist(), ex[clear].tolist(),
                          ey[clear].tolist())]
    found.sort()
    # Keep a varied selection, many routes differ by only a few pixels.
    kept, seen = [], {}
    for route in found:
        key = (route[1], route[3][1] // 12)
        if seen.get(key, 0) < 4:
            seen[key] = seen.get(key, 0) + 1
            kept.append(route)
    return kept


def place_labels(options, width, row):
    """Chooses one route per label so that lines and texts stay apart."""
    def segments(route):
        _, way, dot, elbow = route
        return [(dot, elbow), (elbow, (0 if way == "left" else width,
                                       elbow[1]))]

    def compatible(a, b):
        if a[1] == b[1] and abs(a[3][1] - b[3][1]) < row:
            return False
        return not any(crosses(*p, *q) for p in segments(a)
                       for q in segments(b))
    best, lowest = None, math.inf
    order = list(range(len(options)))
    shuffler = random.Random(0)  # same picture on every run
    for _ in range(150):
        chosen, total = {}, 0
        for i in order:
            route = next((o for o in options[i]
                          if all(compatible(o, c) for c in chosen.values())),
                         None)
            if route is None:
                break
            chosen[i] = route
            total += route[0]
        else:
            if total < lowest:
                best, lowest = chosen, total
        shuffler.shuffle(order)
    return best


def annotate(scene, picture, owner, cells, face_centers):
    """Adds labels beside the scene, with lines that avoid other blocks."""
    font = ImageFont.load_default(17)
    pad, gap, row, margin = 26, 22, 30, 36
    # Room above and below the blocks for lines to go around them.
    owner = np.pad(owner, ((margin, margin), (margin, margin)))
    height, width = owner.shape
    options = []
    for position, text, _, side in scene.labels:
        if position not in cells:
            fail(f"label '{text}' is on an empty position {position}")
        centers = [center + margin for center in face_centers(position)]
        options.append(routes(owner, cells[position], centers, side))
        if not options[-1]:
            fail(f"no line can reach '{text}' without covering another block. "
                 "Turn the camera, rearrange the scene or drop the label.")
    placed = place_labels(options, width, row)
    if placed is None:
        fail("the labels do not fit without crossing lines. Use fewer labels "
             "or set their side.")

    room = {"left": pad, "right": pad}
    for i, (_, text, _, _) in enumerate(scene.labels):
        way = placed[i][1]
        room[way] = max(room[way], pad + gap - margin + font.getlength(text))
    left = int(room["left"])
    total = (left + width + int(room["right"]), height)
    result = Image.new("RGBA", total)
    canvas = ImageDraw.Draw(result)
    canvas.rounded_rectangle((0, 0, total[0] - 1, total[1] - 1), 14,
                             fill=scene.background)
    result.alpha_composite(picture, (left + margin, margin))
    for i, (_, text, tint, _) in enumerate(scene.labels):
        _, way, dot, elbow = placed[i]
        sign = -1 if way == "left" else 1
        edge = left + (margin if way == "left" else width - margin)
        end = (edge + sign * (gap - 8), elbow[1])
        dot = (left + dot[0], dot[1])
        elbow = (left + elbow[0], elbow[1])
        # An elbow beyond the end of the line would make it double back.
        if (elbow[0] - end[0]) * sign > 0:
            elbow = end
        for line, thick in (("#000000", 5), (tint, 2)):
            canvas.line([dot, elbow, end], fill=line, width=thick,
                        joint="curve")
        canvas.ellipse((dot[0] - 5, dot[1] - 5, dot[0] + 5, dot[1] + 5),
                       fill=tint, outline="#000000", width=2)
        canvas.text((edge + sign * gap, elbow[1]), text, font=font, fill=tint,
                    anchor="rm" if way == "left" else "lm")
    return result


def contact_sheet(textures, names):
    cell = 170
    sheet = Image.new("RGBA", (cell * min(6, len(names)),
                               (cell + 20) * math.ceil(len(names) / 6)),
                      "#665577")
    canvas = ImageDraw.Draw(sheet)
    for i, name in enumerate(names):
        x, y = i % 6 * cell, i // 6 * (cell + 20)
        image = textures.get(name)
        if image is None:
            fail(f"texture {name} not found")
        sheet.alpha_composite(image.resize((160, 160), Image.NEAREST),
                              (x + 5, y + 5))
        canvas.text((x + 5, y + 168), name.split("/")[-1][:26], fill="white")
    return sheet


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    parser.add_argument("command", choices=["render", "find", "show"])
    parser.add_argument("arguments", nargs="+")
    parser.add_argument("-o", "--output", type=Path)
    parser.add_argument("--instance", default=os.environ.get("MC_INSTANCE"))
    parser.add_argument("--pack", action="append",
                        help="resource pack zip or folder, repeat for more, "
                        "highest priority first (default: packs enabled in "
                        "options.txt)")
    options = parser.parse_args()
    if not options.instance:
        fail("set MC_INSTANCE or pass --instance")
    textures = Textures(Path(options.instance), options.pack)

    if options.command == "find":
        for texture, labels in sorted(textures.find(options.arguments[0])
                                      .items()):
            print(f"{texture}   [{', '.join(labels)}]")
        return
    if options.command == "show":
        if not options.output:
            fail("show needs -o OUT.png")
        contact_sheet(textures, options.arguments).save(options.output)
        return
    catalog = json.loads(CATALOG.read_text("utf8"))
    for name in options.arguments:
        path = Path(name)
        output = options.output or path.with_suffix(".png")
        render(Scene(path, catalog), textures).save(output, optimize=True)
        print(f"wrote {output}")
    for texture, label in sorted(textures.used.items()):
        print(f"  {texture}   <- {label}")


if __name__ == "__main__":
    main()
