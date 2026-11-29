import itertools
import math


def camera_distance(extents):
    # Geometry has been centered and scaled to a unit longest side in both renderers.
    # Fit all eight corners within 90% of the width and height of the 34° view.
    def unit(v):
        return tuple(x / math.hypot(*v) for x in v)

    def dot(a, b):
        return sum(x * y for x, y in zip(a, b))

    z = unit((0.70, 0.48, 1.22))
    x = unit((z[2], 0, -z[0]))
    y = (z[1] * x[2], z[2] * x[0] - z[0] * x[2], -z[1] * x[0])
    half_scale = 0.5 / max(extents)
    slope = 0.90 * math.tan(math.radians(17))
    corners = itertools.product(*[(-v * half_scale, v * half_scale) for v in extents])
    return max(dot(p, z) + max(abs(dot(p, x)) / 1.5, abs(dot(p, y))) / slope for p in corners)
