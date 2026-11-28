import simd

/// モデルを原点中心・最大辺 targetExtent に正規化する scale と translation を返す。
/// extents が 0 や非有限のとき (空シーン等) は scale 1 で中心移動のみ。
func framingTransform(
    center: SIMD3<Float>,
    extents: SIMD3<Float>,
    targetExtent: Float = 1.0
) -> (scale: Float, translation: SIMD3<Float>) {
    guard center.x.isFinite, center.y.isFinite, center.z.isFinite else {
        return (1.0, .zero)
    }
    let fallback: (Float, SIMD3<Float>) = (1.0, -center)
    guard extents.x.isFinite, extents.y.isFinite, extents.z.isFinite,
          targetExtent.isFinite, targetExtent > 0 else { return fallback }
    let maxExtent = max(extents.x, max(extents.y, extents.z))
    guard maxExtent > 0, maxExtent.isFinite else {
        return fallback
    }
    let scale = targetExtent / maxExtent
    let translation = -center * scale
    guard scale.isFinite, scale > 0,
          translation.x.isFinite, translation.y.isFinite, translation.z.isFinite else {
        return fallback
    }
    return (scale, translation)
}
