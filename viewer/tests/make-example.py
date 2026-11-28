"""Regenerate the fictional living room GLB and its matching vector floor plan."""

import json, math, struct
from pathlib import Path

output = Path(__file__).resolve().parents[1] / "public" / "example"
output.mkdir(parents=True, exist_ok=True)
binary, views, accessors, meshes, nodes, mats = bytearray(), [], [], [], [], []


def accessor(values, size, indices=False):
    rows = [v if isinstance(v, tuple) else (v,) for v in values]
    while len(binary) % 4:
        binary.append(0)
    offset = len(binary)
    flat = [v for row in rows for v in row]
    binary.extend(struct.pack("<" + ("H" if indices else "f") * len(flat), *flat))
    views.append(dict(buffer=0, byteOffset=offset, byteLength=len(binary) - offset))
    accessors.append(
        dict(
            bufferView=len(views) - 1,
            componentType=5123 if indices else 5126,
            count=len(rows),
            type="SCALAR" if size == 1 else "VEC3",
            min=list(map(min, zip(*rows))),
            max=list(map(max, zip(*rows))),
        )
    )
    return len(accessors) - 1


def geometry(sides):
    p, n, idx = [], [], []
    for normal, corners in sides:
        off = len(p)
        p.extend(corners)
        n.extend([normal] * len(corners))
        for i in range(1, len(corners) - 1):
            idx.extend([off, off + i, off + i + 1])
    return {
        "attributes": {"POSITION": accessor(p, 3), "NORMAL": accessor(n, 3)},
        "indices": accessor(idx, 1, True),
    }


def cube():
    sides = []
    for axis in range(3):
        for sign in (-1, 1):
            normal = [0, 0, 0]
            normal[axis] = sign
            corners = []
            for a, b in [(-1, -1), (1, -1), (1, 1), (-1, 1)]:
                point = [0, 0, 0]
                point[axis] = sign * 0.5
                point[(axis + 1) % 3] = a * 0.5
                point[(axis + 2) % 3] = b * 0.5
                corners.append(tuple(point))
            sides.append((tuple(normal), corners if sign == 1 else corners[::-1]))
    return geometry(sides)


def cylinder():
    sides = []
    circle = [
        (math.cos(2 * math.pi * i / 24) * 0.5, math.sin(2 * math.pi * i / 24) * 0.5)
        for i in range(24)
    ]
    for y in (-0.5, 0.5):
        sides.append(
            ((0, 2 * y, 0), [(x, y, z) for x, z in (circle if y < 0 else circle[::-1])])
        )
    for i, (x, z) in enumerate(circle):
        a, b = circle[(i + 1) % len(circle)]
        sides.append(
            ((x + a, 0, z + b), [(x, -0.5, z), (x, 0.5, z), (a, 0.5, b), (a, -0.5, b)])
        )
    return geometry(sides)


primitives = {"box": cube(), "round": cylinder()}
palette = {}
reuse = {}


def piece(name, x, y, z, w, h, d, color, shape="box", yaw=0):
    if color not in palette:
        palette[color] = len(mats)
        srgb = [int(color[i : i + 2], 16) / 255 for i in (0, 2, 4)]
        lin = [
            v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in srgb
        ]
        mats.append(
            {
                "pbrMetallicRoughness": {
                    "baseColorFactor": lin + [1],
                    "metallicFactor": 0,
                    "roughnessFactor": 0.83,
                }
            }
        )
    key = (color, shape)
    if key not in reuse:
        reuse[key] = len(meshes)
        meshes.append(
            {"primitives": [{**primitives[shape], "material": palette[color]}]}
        )
    nodes.append(
        {
            "name": name,
            "mesh": reuse[key],
            "translation": [x, y, z],
            "scale": [w, h, d],
            "rotation": [0, math.sin(yaw / 2), 0, math.cos(yaw / 2)],
        }
    )


piece("Foundation", 0, -0.12, 0, 6.18, 0.22, 4.98, "817363")
for i in range(20):
    piece(
        "Floor plank",
        0,
        0.007,
        -2.35 + i * 0.247,
        6.02,
        0.03,
        0.242,
        ["BD9A78", "B28D6B", "C2A383", "C19B79"][i % 4],
    )
piece("West wall", -3, 1.37, 0, 0.14, 2.76, 4.96, "E4DECD")
piece("North wall below window", 0, 0.39, -2.42, 6.08, 0.8, 0.15, "E7E3D7")
piece("North wall above window", 0, 2.48, -2.42, 6.08, 0.55, 0.15, "E7E3D7")
piece("North wall left", -1.81, 1.49, -2.42, 2.45, 1.49, 0.15, "E7E3D7")
piece("North wall right", 2.44, 1.49, -2.42, 1.2, 1.49, 0.15, "E7E3D7")
for x in (-0.59, 0.62, 1.84):
    piece("Window frame", x, 1.51, -2.42, 0.075, 1.46, 0.16, "536665")
for y in (0.79, 2.21):
    piece("Window frame", 0.62, y, -2.42, 2.5, 0.075, 0.16, "536665")
piece("Window sill", 0.62, 0.77, -2.34, 2.62, 0.06, 0.34, "B19475")
piece("Baseboard", -2.9, 0.095, 0, 0.06, 0.16, 4.9, "EDEAE3")
piece("Baseboard", 0, 0.095, -2.33, 6, 0.16, 0.05, "EDEAE3")
piece("Rug border", -0.35, 0.046, 0.1, 3.95, 0.025, 2.97, "A59173")
piece("Woven rug", -0.35, 0.063, 0.1, 3.81, 0.02, 2.84, "D2C6AD")
for i in range(14):
    piece("Woven detail", -0.35, 0.075, -1.16 + i * 0.19, 3.72, 0.002, 0.012, "B9AC96")
piece("Sofa base", -2.08, 0.29, 0.18, 1.02, 0.37, 2.27, "636C5C")
piece("Sofa back", -2.59, 0.61, 0.18, 0.2, 0.86, 2.47, "77806D")
for z in (-1, 1.36):
    piece("Armrest", -2.08, 0.49, z, 1.17, 0.53, 0.18, "89927B")
for z in (-0.38, 0.74):
    piece("Seat cushion", -2.03, 0.53, z, 0.89, 0.23, 1.08, "A3AC92")
    piece("Back cushion", -2.39, 0.79, z, 0.24, 0.48, 1.04, "939C85")
for z in (-0.86, 1.2):
    piece("Sofa leg", -1.69, 0.13, z, 0.11, 0.23, 0.11, "564B40")
piece("Coffee table base", -0.34, 0.28, 0.14, 0.57, 0.43, 0.57, "8A654D", "round")
piece("Coffee table", -0.34, 0.51, 0.14, 1.18, 0.08, 1.18, "A17856", "round")
piece("Book", -0.48, 0.578, 0.12, 0.34, 0.05, 0.25, "EEE8D9", yaw=0.23)
piece("Book cover", -0.48, 0.612, 0.12, 0.34, 0.016, 0.25, "4D655C", yaw=0.23)
piece("Bowl", -0.06, 0.60, 0.21, 0.22, 0.09, 0.22, "AB7962", "round")
for x in (0.84, 1.57):
    for z in (-1.36, -0.68):
        piece("Chair leg", x, 0.28, z, 0.08, 0.5, 0.08, "86664E")
piece("Chair seat", 1.2, 0.51, -1.02, 0.92, 0.2, 0.85, "BF9874")
piece("Chair back", 1.2, 0.8, -1.41, 0.92, 0.59, 0.12, "BC916D")
piece("Seat pad", 1.20, 0.638, -1.02, 0.78, 0.06, 0.69, "D1B491")
for x in (0.75, 1.65):
    piece("Chair arm", x, 0.70, -1.01, 0.08, 0.07, 0.75, "856247")
piece("Art frame", -2.90, 1.67, -0.22, 0.065, 0.92, 0.7, "765E48")
piece("Art paper", -2.85, 1.67, -0.22, 0.02, 0.83, 0.61, "F3ECDF")
piece("Art print", -2.837, 1.65, -0.22, 0.015, 0.56, 0.40, "A3AEA0")
piece("Cabinet", 1.82, 0.41, 1.93, 1.8, 0.66, 0.44, "A38162")
piece("Cabinet top", 1.82, 0.77, 1.93, 1.88, 0.07, 0.51, "916D50")
piece("Planter", 2.28, 0.91, 1.92, 0.27, 0.23, 0.27, "AE7F62", "round")
for i in range(7):
    a = i * 2.4
    piece(
        "Plant leaf",
        2.28 + math.sin(a) * 0.07,
        1.12 + i * 0.014,
        1.92 + math.cos(a) * 0.07,
        0.09,
        0.24,
        0.15,
        "6F866D" if i % 2 else "85997C",
        "round",
        a,
    )
scene = {
    "asset": {"version": "2.0", "generator": "OpenWalkthrough synthetic example"},
    "scene": 0,
    "scenes": [{"nodes": list(range(len(nodes)))}],
    "nodes": nodes,
    "meshes": meshes,
    "materials": mats,
    "buffers": [{"byteLength": len(binary)}],
    "bufferViews": views,
    "accessors": accessors,
}
encoded = json.dumps(scene, separators=(",", ":")).encode()
encoded += b" " * ((-len(encoded)) % 4)
binary += b"\0" * ((-len(binary)) % 4)
(output / "Living room.glb").write_bytes(
    struct.pack("<4sII", b"glTF", 2, 28 + len(encoded) + len(binary))
    + struct.pack("<I4s", len(encoded), b"JSON")
    + encoded
    + struct.pack("<I4s", len(binary), b"BIN\0")
    + binary
)
# Simple vector PDF, including the two measured-style walls and matching furniture.
stream = b"""0.96 0.96 0.93 rg 0 0 500 420 re f\n0.1 0.22 0.18 rg BT /F1 22 Tf 36 367 Td (Living room) Tj ET\nBT /F1 11 Tf 36 348 Td (Example walkthrough - furniture layout) Tj ET\n0.9 0.84 0.74 rg 67 68 360 290 re f\n0.67 0.64 0.55 rg 119 124 230 166 re f\n0.50 0.57 0.46 rg 90 152 60 133 re f\n0.54 0.42 0.32 rg 203 182 57 50 re f 330 97 52 43 re f 331 298 76 23 re f\n0.14 0.24 0.2 RG 5 w 67 68 m 67 358 l 190 358 l S 342 358 m 427 358 l S\n0.38 0.58 0.59 RG 2 w 190 358 m 342 358 l S\n0.22 0.30 0.27 rg BT /F1 10 Tf 67 43 Td (Floor plan   /   metres) Tj ET\n"""
objs = [
    b"<< /Type /Catalog /Pages 2 0 R >>",
    b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
    b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 500 420] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
    b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"endstream",
]
buf = bytearray(b"%PDF-1.4\n")
offsets = [0]
for i, obj in enumerate(objs, 1):
    offsets.append(len(buf))
    buf += f"{i} 0 obj\n".encode() + obj + b"\nendobj\n"
pos = len(buf)
buf += (
    b"xref\n0 6\n0000000000 65535 f \n"
    + b"".join(f"{n:010} 00000 n \n".encode() for n in offsets[1:])
    + f"trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n{pos}\n%%EOF\n".encode()
)
(output / "Floor plan.pdf").write_bytes(buf)
