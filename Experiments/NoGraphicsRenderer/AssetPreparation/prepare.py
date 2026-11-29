"""Prepare the full-detail static meshopt/BasisU layout used by the local ABO export."""
import ctypes as C
from functools import lru_cache
import hashlib
import json
import math
import mmap
import os
from pathlib import Path
import struct
import tempfile

MAGIC = b"ABOMTL01"
HEADER = struct.Struct("<8sII")


@lru_cache
def library(path):
    lib = C.CDLL(str(path))
    ptr, size, uint = C.c_void_p, C.c_size_t, C.c_uint32
    for name, args, result in [
        ("blocks_open", [ptr, size, C.POINTER(uint)], ptr),
        ("blocks_mip", [ptr, uint, size], ptr), ("blocks_close", [ptr], None),
        ("meshopt_decodeVertexBuffer", [ptr, size, size, ptr, size], C.c_int),
        ("meshopt_decodeIndexBuffer", [ptr, size, size, ptr, size], C.c_int),
        ("meshopt_decodeFilterOct", [ptr, size, size], None),
        ("indices_fit", [ptr, size, size, size], C.c_bool),
    ]:
        func = getattr(lib, name)
        func.argtypes, func.restype = args, result
    return lib


def require(ok, message):
    if not ok:
        raise ValueError(message)


def prepare(source, dest, lib_path, distance):
    raw = source.read_bytes()
    require(len(raw) >= 28, "Truncated GLB")
    magic, version, total, n, kind = struct.unpack_from("<5I", raw)
    require((magic, version, total, kind) == (0x46546C67, 2, len(raw), 0x4E4F534A)
            and n <= total - 28, "Invalid GLB header")
    doc = json.loads(raw[20:20+n])
    length, kind = struct.unpack_from("<2I", raw, 20+n)
    start = 28+n
    require(kind == 0x004E4942 and length == total-start, "Invalid BIN chunk")
    require(not doc.get("skins") and not doc.get("animations"), "Expected static model")
    lib = library(lib_path)
    # C borrows the immutable bytes only for the duration of this call.
    address = C.cast(C.c_char_p(raw), C.c_void_p).value + start

    def span(view):
        off, size = view.get("byteOffset", 0), view["byteLength"]
        require(view["buffer"] == 0 and 0 <= off <= length and 0 < size <= length-off, "Invalid BIN range")
        return address + off, size

    def entry(array, index):
        require(isinstance(index, int) and 0 <= index < len(array), "Invalid glTF reference")
        return array[index]

    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as out:
        temp = Path(out.name)
        try:
            out.write(bytes(HEADER.size))

            def put(data):
                out.write(bytes(-out.tell() % 256))
                offset = out.tell()
                out.write(data)
                return offset

            views, decoded = doc["bufferViews"], {}

            def accessor(index, semantic):
                a = entry(doc["accessors"], index)
                vi = a["bufferView"]
                v = entry(views, vi)
                e = v["extensions"]["EXT_meshopt_compression"]
                count, stride = e["count"], e["byteStride"]
                formats = {"POSITION": [(5122, "VEC3", True, 8)], "NORMAL": [(5120, "VEC3", True, 4)],
                           "TEXCOORD_0": [(5123, "VEC2", True, 4), (5126, "VEC2", False, 8)],
                           "indices": [(5123, "SCALAR", False, 2), (5125, "SCALAR", False, 4)]}
                require((a["componentType"], a["type"], a.get("normalized", False), stride) in formats[semantic]
                        and not a.get("sparse"), "Unsupported accessor " + semantic)
                require(e["mode"] == ("TRIANGLES" if semantic == "indices" else "ATTRIBUTES")
                        and e.get("filter", "NONE") == ("OCTAHEDRAL" if semantic == "NORMAL" else "NONE"),
                        "Unsupported meshopt encoding")
                require(count > 0 and count*stride == v["byteLength"] and count*stride <= 512*1024**2,
                        "Invalid decoded view size")
                if vi not in decoded:
                    buf = C.create_string_buffer(count*stride)
                    src, size = span(e)
                    decode = lib.meshopt_decodeIndexBuffer if semantic == "indices" else lib.meshopt_decodeVertexBuffer
                    require(decode(buf, count, stride, src, size) == 0, "meshopt decode failed")
                    if semantic == "NORMAL":
                        lib.meshopt_decodeFilterOct(buf, count, stride)
                    decoded[vi] = (buf, put(buf))
                buf, offset = decoded[vi]
                off, used = a.get("byteOffset", 0), a["count"]*stride
                require(a["count"] > 0 and off >= 0 and off % stride == 0 and off+used <= len(buf), "Invalid accessor range")
                if (offset+off) % 4:  # Metal's index buffer offset needs four-byte alignment.
                    offset = put(memoryview(buf).cast("B")[off:off+used])
                else:
                    offset += off
                return offset, a["count"], stride, C.addressof(buf)+off, a

            images, image_keys = [], {}
            def texture(info, srgb):
                if not info:
                    return -1
                require(info.get("texCoord", 0) == 0 and not info.get("extensions"), "Unsupported UV parameters")
                t = entry(doc["textures"], info["index"])
                sampler = entry(doc["samplers"], t["sampler"]) if "sampler" in t else {}
                require(sampler.get("wrapS", 10497) == sampler.get("wrapT", 10497) == 10497 and
                        sampler.get("magFilter", 9729) == 9729 and sampler.get("minFilter", 9987) in (9985, 9987),
                        "Unsupported sampler")
                nearest = sampler.get("minFilter") == 9985
                im = t["extensions"]["KHR_texture_basisu"]["source"]
                key = im, srgb, nearest
                if key in image_keys:
                    return image_keys[key]
                source_image = entry(doc["images"], im)
                require(source_image["mimeType"] == "image/ktx2", "Expected KTX2 image")
                ptr, length = span(entry(views, source_image["bufferView"]))
                shape = (C.c_uint32*4)()
                ktx = lib.blocks_open(ptr, length, shape)
                require(ktx, "Basis transcode failed")
                try:
                    w, h, levels, block = shape
                    offsets = []
                    for level in range(levels):
                        mip_w, mip_h = max(1, w >> level), max(1, h >> level)
                        size = ((mip_w+3)//4)*((mip_h+3)//4)*block
                        ptr = lib.blocks_mip(ktx, level, size)
                        require(ptr, "Invalid compressed mip")
                        offsets.append(put((C.c_ubyte*size).from_address(ptr)))
                    image_keys[key] = len(images)
                    images.append(dict(w=w, h=h, block=block, srgb=srgb, nearest=nearest, offsets=offsets))
                    return image_keys[key]
                finally:
                    lib.blocks_close(ktx)

            materials = []
            for m in doc["materials"]:
                require(not m.get("extensions") and not m.get("doubleSided"), "Unsupported material")
                pbr = m.get("pbrMetallicRoughness", {})
                normal, ao = m.get("normalTexture", {}), m.get("occlusionTexture", {})
                alpha = ["OPAQUE", "MASK", "BLEND"].index(m.get("alphaMode", "OPAQUE"))
                materials.append(dict(base=pbr.get("baseColorFactor", [1]*4),
                    emissive=m.get("emissiveFactor", [0]*3), alpha=alpha, cutoff=m.get("alphaCutoff", 0.5),
                    factors=[pbr.get("roughnessFactor", 1), pbr.get("metallicFactor", 1), normal.get("scale", 1), ao.get("strength", 1)],
                    maps=[texture(pbr.get("baseColorTexture"), True), texture(pbr.get("metallicRoughnessTexture"), False),
                          texture(normal, False), texture(ao, False), texture(m.get("emissiveTexture"), True)]))

            draws = []
            scene = entry(doc["scenes"], doc.get("scene", 0))
            pending = [(node, [1]*3, [0]*3) for node in scene["nodes"]]
            visited = set()
            while pending:
                index, parent_scale, parent_pos = pending.pop()
                require(index not in visited, "Repeated scene node")
                visited.add(index)
                node = entry(doc["nodes"], index)
                require(not any(k in node for k in ("rotation", "matrix", "skin")), "Unsupported node transform")
                scale = [a*b for a,b in zip(parent_scale, node.get("scale", [1]*3))]
                shift = [p+a*b for p,a,b in zip(parent_pos, parent_scale, node.get("translation", [0]*3))]
                require(len(scale) == len(shift) == 3 and all(math.isfinite(v) for v in scale+shift)
                        and all(scale), "Invalid transform")
                pending.extend((child, scale, shift) for child in node.get("children", []))
                if "mesh" not in node:
                    continue
                for prim in entry(doc["meshes"], node["mesh"])["primitives"]:
                    require(prim.get("mode", 4) == 4 and not prim.get("targets"), "Unsupported primitive")
                    p, vertices, _, _, bounds = accessor(prim["attributes"]["POSITION"], "POSITION")
                    n, normals, _, _, _ = accessor(prim["attributes"]["NORMAL"], "NORMAL")
                    u, coords, uv_stride, _, _ = accessor(prim["attributes"]["TEXCOORD_0"], "TEXCOORD_0")
                    i, count, index_stride, ptr, _ = accessor(prim["indices"], "indices")
                    require(vertices == normals == coords and count % 3 == 0 and
                            lib.indices_fit(ptr, count, index_stride, vertices), "Invalid indexed geometry")
                    corners = [[max(-1, v/32767)*s+t for v,s,t in zip(bounds[k], scale, shift)] for k in ("min","max")]
                    entry(materials, prim["material"])
                    draws.append(dict(p=p, n=n, u=u, i=i, vertices=vertices, count=count, wide=index_stride==4,
                        floatUV=uv_stride==8, scale=scale, shift=shift, material=prim["material"],
                        lo=list(map(min,*corners)), hi=list(map(max,*corners))))
            require(draws, "Empty default scene")
            meta = json.dumps(dict(draws=draws, materials=materials, images=images, distance=distance,
                sourceSHA256=hashlib.sha256(raw).hexdigest()), allow_nan=False, separators=(",",":")).encode()
            offset = out.tell()
            out.write(meta)
            out.truncate((out.tell()+mmap.PAGESIZE-1)//mmap.PAGESIZE*mmap.PAGESIZE)
            out.seek(0)
            out.write(HEADER.pack(MAGIC, offset, len(meta)))
            out.close()
            os.replace(temp, dest)
        finally:
            temp.unlink(missing_ok=True)
