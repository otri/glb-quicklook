// Copyright 2020 The Khronos Group Inc.
// SPDX-License-Identifier: Apache-2.0
// Metal adaptation of assembly/uastc/{astc,lib/common,lib/patterns}.ts at
// https://github.com/KhronosGroupArchives/Basis-Universal-Transcoders/tree/25063d141a58049eee74b06534d9ce77de4370c4
// Each lane repacks one inflated 128-bit UASTC LDR block into ASTC 4x4.
#include <metal_stdlib>
using namespace metal;

constant uchar tritEncoding[] = {
    0x0, 0x1, 0x2, 0x4, 0x5, 0x6, 0x8, 0x9, 0xa, 0x10, 0x11, 0x12,
    0x14, 0x15, 0x16, 0x18, 0x19, 0x1a, 0x3, 0x7, 0xb, 0x13, 0x17, 0x1b,
    0xc, 0xd, 0xe, 0x20, 0x21, 0x22, 0x24, 0x25, 0x26, 0x28, 0x29, 0x2a,
    0x30, 0x31, 0x32, 0x34, 0x35, 0x36, 0x38, 0x39, 0x3a, 0x23, 0x27, 0x2b,
    0x33, 0x37, 0x3b, 0x2c, 0x2d, 0x2e, 0x40, 0x41, 0x42, 0x44, 0x45, 0x46,
    0x48, 0x49, 0x4a, 0x50, 0x51, 0x52, 0x54, 0x55, 0x56, 0x58, 0x59, 0x5a,
    0x43, 0x47, 0x4b, 0x53, 0x57, 0x5b, 0x4c, 0x4d, 0x4e, 0x80, 0x81, 0x82,
    0x84, 0x85, 0x86, 0x88, 0x89, 0x8a, 0x90, 0x91, 0x92, 0x94, 0x95, 0x96,
    0x98, 0x99, 0x9a, 0x83, 0x87, 0x8b, 0x93, 0x97, 0x9b, 0x8c, 0x8d, 0x8e,
    0xa0, 0xa1, 0xa2, 0xa4, 0xa5, 0xa6, 0xa8, 0xa9, 0xaa, 0xb0, 0xb1, 0xb2,
    0xb4, 0xb5, 0xb6, 0xb8, 0xb9, 0xba, 0xa3, 0xa7, 0xab, 0xb3, 0xb7, 0xbb,
    0xac, 0xad, 0xae, 0xc0, 0xc1, 0xc2, 0xc4, 0xc5, 0xc6, 0xc8, 0xc9, 0xca,
    0xd0, 0xd1, 0xd2, 0xd4, 0xd5, 0xd6, 0xd8, 0xd9, 0xda, 0xc3, 0xc7, 0xcb,
    0xd3, 0xd7, 0xdb, 0xcc, 0xcd, 0xce, 0x60, 0x61, 0x62, 0x64, 0x65, 0x66,
    0x68, 0x69, 0x6a, 0x70, 0x71, 0x72, 0x74, 0x75, 0x76, 0x78, 0x79, 0x7a,
    0x63, 0x67, 0x6b, 0x73, 0x77, 0x7b, 0x6c, 0x6d, 0x6e, 0xe0, 0xe1, 0xe2,
    0xe4, 0xe5, 0xe6, 0xe8, 0xe9, 0xea, 0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xf6,
    0xf8, 0xf9, 0xfa, 0xe3, 0xe7, 0xeb, 0xf3, 0xf7, 0xfb, 0xec, 0xed, 0xee,
    0x1c, 0x1d, 0x1e, 0x3c, 0x3d, 0x3e, 0x5c, 0x5d, 0x5e, 0x9c, 0x9d, 0x9e,
    0xbc, 0xbd, 0xbe, 0xdc, 0xdd, 0xde, 0x1f, 0x3f, 0x5f, 0x9f, 0xbf, 0xdf,
    0x7c, 0x7d, 0x7e, 0x0, 0x0, 0x0, 0x0, 0x0,
};
constant uchar quintEncoding[] = {
    0x0, 0x1, 0x2, 0x3, 0x4, 0x8, 0x9, 0xa, 0xb, 0xc, 0x10, 0x11,
    0x12, 0x13, 0x14, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x5, 0xd, 0x15, 0x1d,
    0x6, 0x20, 0x21, 0x22, 0x23, 0x24, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x30,
    0x31, 0x32, 0x33, 0x34, 0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x25, 0x2d, 0x35,
    0x3d, 0xe, 0x40, 0x41, 0x42, 0x43, 0x44, 0x48, 0x49, 0x4a, 0x4b, 0x4c,
    0x50, 0x51, 0x52, 0x53, 0x54, 0x58, 0x59, 0x5a, 0x5b, 0x5c, 0x45, 0x4d,
    0x55, 0x5d, 0x16, 0x60, 0x61, 0x62, 0x63, 0x64, 0x68, 0x69, 0x6a, 0x6b,
    0x6c, 0x70, 0x71, 0x72, 0x73, 0x74, 0x78, 0x79, 0x7a, 0x7b, 0x7c, 0x65,
    0x6d, 0x75, 0x7d, 0x1e, 0x66, 0x67, 0x46, 0x47, 0x26, 0x6e, 0x6f, 0x4e,
    0x4f, 0x2e, 0x76, 0x77, 0x56, 0x57, 0x36, 0x7e, 0x7f, 0x5e, 0x5f, 0x3e,
    0x27, 0x2f, 0x37, 0x3f, 0x1f, 0x0, 0x0, 0x0,
};
constant ushort threeSubsetsPatternIndices[] = {
    0x104, 0x4a, 0x20, 0x9c, 0xb7, 0xf, 0x2e9, 0x0, 0x14f, 0x386, 0xfe, 0x0,
};
constant ushort twoSubsetsModeIndex7PatternIndices[] = {
    0x24, 0x30, 0x3d, 0x89, 0xa1, 0xb7, 0xe2, 0x119, 0x12e, 0x133, 0x1df, 0x1ef,
    0x251, 0x252, 0x25d, 0x31f, 0x32c, 0x3dc, 0x3e1, 0x0,
};
constant ushort twoSubsetsPatternIndices[] = {
    0x1c, 0x14, 0x10, 0x1d, 0x5b, 0x9, 0x6b, 0x48, 0x95, 0xcc, 0x32, 0x72,
    0x1f0, 0x11, 0x4e, 0x27, 0xfc, 0x33c, 0x2b, 0x9c, 0x74, 0xd2, 0x1dc, 0x111,
    0x2ac, 0x167, 0xf6, 0xc3, 0x2b6, 0x20c, 0x0, 0x0,
};
constant uchar modes[] = {
    0xb, 0x0, 0xa, 0x3, 0xb, 0xf, 0xc, 0x7, 0xb, 0x12, 0xa, 0x5,
    0xb, 0xe, 0xc, 0x9, 0xb, 0x0, 0xa, 0x4, 0xb, 0x10, 0xc, 0x8,
    0xb, 0x12, 0xa, 0x6, 0xb, 0x2, 0xc, 0xd, 0xb, 0x0, 0xa, 0x3,
    0xb, 0x11, 0xc, 0x7, 0xb, 0x12, 0xa, 0x5, 0xb, 0xe, 0xc, 0x9,
    0xb, 0x0, 0xa, 0x4, 0xb, 0x1, 0xc, 0x8, 0xb, 0x12, 0xa, 0x6,
    0xb, 0x2, 0xc, 0xd, 0xb, 0x0, 0xa, 0x3, 0xb, 0x13, 0xc, 0x7,
    0xb, 0x12, 0xa, 0x5, 0xb, 0xe, 0xc, 0x9, 0xb, 0x0, 0xa, 0x4,
    0xb, 0x10, 0xc, 0x8, 0xb, 0x12, 0xa, 0x6, 0xb, 0x2, 0xc, 0xd,
    0xb, 0x0, 0xa, 0x3, 0xb, 0x11, 0xc, 0x7, 0xb, 0x12, 0xa, 0x5,
    0xb, 0xe, 0xc, 0x9, 0xb, 0x0, 0xa, 0x4, 0xb, 0x1, 0xc, 0x8,
    0xb, 0x12, 0xa, 0x6, 0xb, 0x2, 0xc, 0xd,
};
constant uchar unq11Table[] = {
    0x0, 0xff, 0x45, 0xba, 0x17, 0xe8, 0x5c, 0xa3, 0x2e, 0xd1, 0x74, 0x8b,
};
constant uchar unq39Table[] = {
    0x0, 0xff, 0x20, 0xdf, 0x41, 0xbe, 0x61, 0x9e, 0x6, 0xf9, 0x27, 0xd8,
    0x47, 0xb8, 0x68, 0x97, 0xd, 0xf2, 0x2d, 0xd2, 0x4e, 0xb1, 0x6e, 0x91,
    0x13, 0xec, 0x34, 0xcb, 0x54, 0xab, 0x75, 0x8a, 0x1a, 0xe5, 0x3a, 0xc5,
    0x5b, 0xa4, 0x7b, 0x84,
};
constant uchar unq47Table[] = {
    0x0, 0xff, 0x10, 0xef, 0x20, 0xdf, 0x30, 0xcf, 0x41, 0xbe, 0x51, 0xae,
    0x61, 0x9e, 0x71, 0x8e, 0x5, 0xfa, 0x15, 0xea, 0x26, 0xd9, 0x36, 0xc9,
    0x46, 0xb9, 0x56, 0xa9, 0x67, 0x98, 0x77, 0x88, 0xb, 0xf4, 0x1b, 0xe4,
    0x2b, 0xd4, 0x3b, 0xc4, 0x4c, 0xb3, 0x5c, 0xa3, 0x6c, 0x93, 0x7c, 0x83,
};
constant uint modeIndex3Patterns[] = {
    0xcc003300, 0xf00000ff, 0xf000000f, 0xf0000f, 0x44443333, 0x88886666, 0x2222cccc, 0x1111ee00, 0x99994444, 0xf00f00f, 0xc00c0cc0, 0x0,
};
constant ushort modeIndex7Patterns[] = {
    0xf0, 0x4444, 0x133, 0xcc80, 0xf0ff, 0x2222, 0xffc8, 0xccce, 0x3c03, 0xee, 0x7700, 0x3003,
    0xce, 0xff80, 0x6fff, 0x1333, 0x11ff, 0x136c, 0xef, 0x0,
};
constant ushort twoSubsetsPatterns[] = {
    0xcccc, 0x8888, 0x1111, 0xecc8, 0x377f, 0xfeec, 0x137, 0x137f, 0xc800, 0x13, 0xfe80, 0x17ff,
    0x17, 0xff, 0xfff0, 0xfff, 0xff71, 0x8eff, 0x8ce, 0x8c, 0x7310, 0xceff, 0x7331, 0x88c,
    0xceef, 0x6666, 0xf00f, 0x5555, 0xf0f, 0x36c9, 0x0, 0x0,
};

inline uint getTwoSubsetsPatternIndex(uint i) {
  return twoSubsetsPatternIndices[i];
}

inline uint getTwoSubsetsPatternIndexForModeIndex7(uint i) {
  return twoSubsetsModeIndex7PatternIndices[i];
}

inline uint getThreeSubsetsPatternIndex(uint i) {
  return threeSubsetsPatternIndices[i];
}

inline uint packRGBAz4(uint r, uint g, uint b, uint a) {
  return (a << 24) | (b << 16) | (g << 8) | r;
}

inline uint packRGBz5(uint r, uint g, uint b) {
  return (b << 20) | (g << 10) | r;
}

inline ulong packRGBAz8(uint r, uint g, uint b, uint a) {
  return (
    ((ulong)((a << 16) | b) << 32) |
    ((ulong)((g << 16) | r) <<  0)
  );
}

inline uint sumUnq31(uint r, uint g, uint b) {
  return ((r + g + b) << 3) + (r >> 2) + (g >> 2) + (b >> 2);
}

inline uint packTrits(uint t0, uint t1, uint t2, uint t3, uint t4) {
  const auto t = t0 + 3 * (t1 + 3 * (t2 + 3 * (t3 + 3 * t4)));
  return tritEncoding[t];
}

inline uint interleaveTrits2(uint t) {
  return (
    ((t & 0x80) << 10) |
    ((t & 0x60) <<  8) |
    ((t & 0x10) <<  6) |
    ((t & 0x0C) <<  4) |
    ((t & 0x03) <<  2)
  );
}

inline uint interleaveBits2T(
  uint v0, uint v1, uint v2, uint v3, uint v4
) {
  return (
    (v4 << 15) |
    (v3 << 11) |
    (v2 <<  8) |
    (v1 <<  4) |
    (v0 <<  0)
  );
}

inline uint interleaveTrits4(uint t) {
  return (
    ((t & 0x80) << 20) |
    ((t & 0x60) << 16) |
    ((t & 0x10) << 12) |
    ((t & 0x0C) <<  8) |
    ((t & 0x03) <<  4)
  );
}

inline ulong interleaveBits4Tx2(
  ulong v0, ulong v1, ulong v2, ulong v3,
  ulong v4, ulong v5, ulong v6, ulong v7
) {
  return (
    (v7 << 40) |
    (v6 << 34) |
    (v5 << 28) |
    (v4 << 23) |
    (v3 << 17) |
    (v2 << 12) |
    (v1 <<  6) |
    (v0 <<  0)
  );
}

inline ulong interleaveTrits6(ulong t) {
  return (
    ((t & 0x80) << 30) |
    ((t & 0x60) << 24) |
    ((t & 0x10) << 18) |
    ((t & 0x0C) << 12) |
    ((t & 0x03) <<  6)
  );
}

inline ulong interleaveBits6Tx2(
  ulong v0, ulong v1, ulong v2, ulong v3,
  ulong v4, ulong v5, ulong v6, ulong v7
) {
  return (
    (v7 << 54) |
    (v6 << 46) |
    (v5 << 38) |
    (v4 << 31) |
    (v3 << 23) |
    (v2 << 16) |
    (v1 <<  8) |
    (v0 <<  0)
  );
}

inline uint packQuints(uint q0, uint q1, uint q2) {
  const auto q = q0 + 5 * (q1 + 5 * q2);
  return quintEncoding[q];
}

inline uint interleaveQuints3(uint q) {
  return (
    ((q & 0x60) << 9) |
    ((q & 0x18) << 6) |
    ((q & 0x07) << 3)
  );
}

inline uint interleaveBits3Qx2(
  uint v0, uint v1, uint v2,
  uint v3, uint v4, uint v5
) {
  return (
    (v5 << 27) |
    (v4 << 22) |
    (v3 << 16) |
    (v2 << 11) |
    (v1 <<  6) |
    (v0 <<  0)
  );
}

inline uint interleaveQuints5(uint q) {
  return (
    ((q & 0x60) << 15) |
    ((q & 0x18) << 10) |
    ((q & 0x07) <<  5)
  );
}

inline ulong interleaveBits5Qx2(
  ulong v0, ulong v1, ulong v2,
  ulong v3, ulong v4, ulong v5) {
  return (
    (v5 << 37) |
    (v4 << 30) |
    (v3 << 22) |
    (v2 << 15) |
    (v1 <<  8) |
    (v0 <<  0)
  );
}

inline uint reverse16(uint v) {
  v = ((v >> 1) & 0x5555) | ((v & 0x5555) << 1);
  v = ((v >> 2) & 0x3333) | ((v & 0x3333) << 2);
  v = ((v >> 4) & 0x0F0F) | ((v & 0x0F0F) << 4);
  v = ((v >> 8) & 0x00FF) | ((v & 0x00FF) << 8);
  return v;
}

inline uint reverse32(uint v) {
  v = ((v >> 1) & 0x55555555) | ((v & 0x55555555) << 1);
  v = ((v >> 2) & 0x33333333) | ((v & 0x33333333) << 2);
  v = ((v >> 4) & 0x0F0F0F0F) | ((v & 0x0F0F0F0F) << 4);
  v = ((v >> 8) & 0x00FF00FF) | ((v & 0x00FF00FF) << 8);
  v = rotate(v, 16u);
  return v;
}

inline ulong reverse64(ulong v) {
  v = ((v >>  1) & 0x5555555555555555) | ((v & 0x5555555555555555) <<  1);
  v = ((v >>  2) & 0x3333333333333333) | ((v & 0x3333333333333333) <<  2);
  v = ((v >>  4) & 0x0F0F0F0F0F0F0F0F) | ((v & 0x0F0F0F0F0F0F0F0F) <<  4);
  v = ((v >>  8) & 0x00FF00FF00FF00FF) | ((v & 0x00FF00FF00FF00FF) <<  8);
  v = ((v >> 16) & 0x0000FFFF0000FFFF) | ((v & 0x0000FFFF0000FFFF) << 16);
  v = rotate(v, 32ul);
  return v;
}

inline uint getModeIndex(uint m) {
  return modes[m];
}

inline uint unpackQuints(uint q) {
  return ((q % 125 / 25) << 8) | ((q % 25 / 5) << 4) | (q % 5);
}

inline uint unpackTrits(uint t) {
  return ((t % 243 / 81) << 8) | ((t % 81 / 27) << 6) | ((t % 27 / 9) << 4) | ((t % 9 / 3) << 2) | (t % 3);
}

inline uint unq11(uint bits, uint trit) {
  const auto i = (trit << 2) | bits;
  return unq11Table[i];
}

inline uint unq39(uint bits, uint quint) {
  const auto i = (quint << 3) | bits;
  return unq39Table[i];
}

inline uint unq47(uint bits, uint trit) {
  const auto i = (trit << 4) | bits;
  return unq47Table[i];
}

inline uint unq159(uint bits, uint quint) {
  const uint a = (bits & 1) ? 511 : 0;
  const uint b = ((bits & 30) << 4) | (bits >> 4);
  return (a & 128) | (((quint * 6 + b) ^ a) >> 2);
}

inline uint unq191(uint bits, uint trit) {
  const uint a = (bits & 1) ? 511 : 0;
  const uint b = ((bits & 62) << 3) | (bits >> 5);
  return (a & 128) | (((trit * 5 + b) ^ a) >> 2);
}

inline uint getThreeSubsetAnchorL(uint i) {
  /**
   * Values are [8, 8, 4, 4, 2, 1, 1, 1, 1, 4, 2]
   */
  return (((uint)0x580016FF >> (i * 3)) & 7) + 1;
}

inline uint getThreeSubsetAnchorH(uint i) {
  /**
   * Values are [10, 12, 12, 8, 3, 3, 2, 9, 2, 8, 6]
   */
  return (uint)((ulong)0x68292338CCA >> (i << 2)) & 0xF;
}

inline uint getTwoSubsetAnchorForModeIndex7(uint i) {
  /**
   * Values are [4, 2, 2, 7, 8, 1, 3, 1, 2, 1, 8, 2, 1, 7, 12, 2, 9, 2, 4]
   */
  return (uint)(((i > 15) ? (ulong)0x429 : (ulong)0x2C71281213187224) >> ((i & 0xF) << 2)) & 0xF;
}

inline uint getTwoSubsetAnchor(uint i) {
  return (uint)(((i > 15) ? (ulong)0x0014141421842181 : (ulong)0xC483B72B73273132) >> ((i & 0xF) << 2)) & 0xF;
}

inline uint getTwoSubsetPattern(uint i) {
  return twoSubsetsPatterns[i];
}

inline uint getTwoSubsetPatternForModeIndex7(uint i) {
  return modeIndex7Patterns[i];
}

inline uint getThreeSubsetPattern(uint i) {
  return modeIndex3Patterns[i];
}

inline ulong triplicate16(ulong v) {
  v = (v | (v << 16)) & 0x0000FF0000FF;
  v = (v | (v <<  8)) & 0x00F00F00F00F;
  v = (v | (v <<  4)) & 0x0C30C30C30C3;
  v = (v | (v <<  2)) & 0x249249249249;
  return v * 7;
}

inline uint duplicate16(uint v) {
  v = (v | (v << 8)) & 0x00FF00FF;
  v = (v | (v << 4)) & 0x0F0F0F0F;
  v = (v | (v << 2)) & 0x33333333;
  v = (v | (v << 1)) & 0x55555555;
  return v * 3;
}

inline ulong2 repackASTC(ulong q0, ulong q1) {
  const ulong voidExtent = 0xFFFFFFFFFFFFFDFC;
  const ulong errorColor = 0xFFFFFFFF0000FFFF;

  ulong r0 = 0;
  ulong r1 = 0;

  auto modeIndex = getModeIndex((uint)q0 & 0x7F);

  // Mode Indices 4 and 7 share a lot of transcoding steps but merging them
  // in a switch-case causes unoptimal compiler output.
  const auto mode4 = modeIndex == 4;
  modeIndex = mode4 ? 7 : modeIndex;

  switch (modeIndex) {
    case 0:
      {
        // Two trits (6 values), 8 + 2 bits
        const auto et0 = unpackTrits((uint)(q0 >> 19) & 0xFF);
        const auto et1 = unpackTrits((uint)(q0 >> 27) & 0x3);

        // 6-bit endpoints
        const auto rl0 = (uint)(q0 >> 29) & 0x3F;
        const auto rh0 = (uint)(q0 >> 35) & 0x3F;
        const auto gl0 = (uint)(q0 >> 41) & 0x3F;
        const auto gh0 = (uint)(q0 >> 47) & 0x3F;
        const auto bl0 = (uint)(q0 >> 53) & 0x3F;
        const auto bh0 = ((uint)(q0 >> 59) & 0x1F) | ((uint)(q1 << 5) & 0x20);

        // 4-bit weights, start at 65
        const auto weights = (q1 & 0xFFFFFFFFFFFFFFF0) | ((q1 >> 1) & 7);

        const auto rl0t = et0 & 3;
        const auto rh0t = (et0 >> 2) & 3;
        const auto gl0t = (et0 >> 4) & 3;
        const auto gh0t = (et0 >> 6) & 3;
        const auto bl0t = et0 >> 8;
        const auto bh0t = et1 & 3;

        const auto swap = (
          (unq191(rl0, rl0t) + unq191(gl0, gl0t) + unq191(bl0, bl0t)) >
          (unq191(rh0, rh0t) + unq191(gh0, gh0t) + unq191(bh0, bh0t))
        );

        const auto t0 = packTrits(
          swap ? rh0t : rl0t, swap ? rl0t : rh0t,
          swap ? gh0t : gl0t, swap ? gl0t : gh0t,
          swap ? bh0t : bl0t);
        const auto t1 = packTrits(
          swap ? bl0t : bh0t,
          0, 0, 0, 0);

        // Pack endpoints & weights
        const auto packedBits = interleaveBits6Tx2(
          swap ? rh0 : rl0, swap ? rl0 : rh0,
          swap ? gh0 : gl0, swap ? gl0 : gh0,
          swap ? bh0 : bl0, swap ? bl0 : bh0,
          0, 0);
        const auto packedTrits = (interleaveTrits6(t1) << 38) | interleaveTrits6(t0);
        const auto packedEndpoints = packedBits | packedTrits;
        const auto packedWeights = reverse64(swap ? ~weights : weights);

        // ASTC Mode 578, CEM 8, 17-bit header
        r0 = (packedEndpoints << 17) | 0x10242;
        r1 = packedWeights;
      }
      break;
    case 1:
      {
        // 8-bit endpoints
        const auto rl0 = (uint)(q0 >> 21) & 0xFF;
        const auto rh0 = (uint)(q0 >> 29) & 0xFF;
        const auto gl0 = (uint)(q0 >> 37) & 0xFF;
        const auto gh0 = (uint)(q0 >> 45) & 0xFF;
        const auto bl0 = (uint)(q0 >> 53) & 0xFF;
        const auto bh0 = ((uint)(q0 >> 61) & 0x07) | ((uint)(q1 << 3) & 0xF8);

        // 2-bit weights, start at 69
        const auto weights = (uint)(((q1 >> 4) & 0xFFFFFFFC) | ((q1 >> 5) & 1));

        // Check blue contraction and pack endpoints & weights
        const auto swap = (rl0 + gl0 + bl0) > (rh0 + gh0 + bh0);
        const auto packedEndpoints = (
          (packRGBAz8(rh0, gh0, bh0, 0) << (swap ? 0 : 8)) |
          (packRGBAz8(rl0, gl0, bl0, 0) << (swap ? 8 : 0))
        );

        const auto packedWeights = reverse32(swap ? ~weights : weights);

        // ASTC Mode 66, CEM 8, 17-bit header
        r0 = (packedEndpoints << 17) | 0x10042;
        r1 = ((ulong)packedWeights << 32) | (packedEndpoints >> 47);
      }
      break;
    case 2:
      {
        const auto pat = (uint)(q0 >> 20) & 0x1F;
        if (pat > 29) {
          r0 = voidExtent;
          r1 = errorColor;
          break;
        }

        // 4-bit endpoints
        const auto rl0 = (uint)(q0 >> 25) & 0xF;
        const auto rh0 = (uint)(q0 >> 29) & 0xF;
        const auto gl0 = (uint)(q0 >> 33) & 0xF;
        const auto gh0 = (uint)(q0 >> 37) & 0xF;
        const auto bl0 = (uint)(q0 >> 41) & 0xF;
        const auto bh0 = (uint)(q0 >> 45) & 0xF;
        const auto rl1 = (uint)(q0 >> 49) & 0xF;
        const auto rh1 = (uint)(q0 >> 53) & 0xF;
        const auto gl1 = (uint)(q0 >> 57) & 0xF;
        const auto gh1 = ((uint)(q0 >> 61) & 0x7) | ((uint)(q1 << 3) & 0x8);
        const auto bl1 = (uint)(q1 >> 1) & 0xF;
        const auto bh1 = (uint)(q1 >> 5) & 0xF;

        // Anchor bits location depends on the pattern index; unset unused bits
        const auto anchor = getTwoSubsetAnchor(pat);
        const ulong loMask = (0xFFFFFFFFFFFFFFFF << ((anchor * 3) + 2)) ^ 0xFFFFFFFFFFFFFFF8;
        const ulong hiMask = (0xFFFFFFFFFFFFFFFF << ((anchor * 3) + 3)) & 0xFFFFFFFFFFFF;

        // 3-bit weights, start at 73
        const auto weights = ((q1 >> 7) & hiMask) | ((q1 >> 8) & loMask) | ((q1 >> 9) & 3);

        // Check blue contraction and pack endpoints & weights
        const auto swap0 = (rl0 + gl0 + bl0) > (rh0 + gh0 + bh0);
        const auto swap1 = (rl1 + gl1 + bl1) > (rh1 + gh1 + bh1);
        const auto packedEndpoints0 = (ulong)(
          (packRGBAz4(rh0, gh0, bh0, 0) << (swap0 ? 0 : 4)) |
          (packRGBAz4(rl0, gl0, bl0, 0) << (swap0 ? 4 : 0))
        );
        const auto packedEndpoints1 = (ulong)(
          (packRGBAz4(rh1, gh1, bh1, 0) << (swap1 ? 0 : 4)) |
          (packRGBAz4(rl1, gl1, bl1, 0) << (swap1 ? 4 : 0))
        );
        const auto packedEndpoints = (packedEndpoints1 << 24) | packedEndpoints0;

        auto packedWeights = weights;
        if (swap0 && swap1) {
          packedWeights ^= 0xFFFFFFFFFFFF;
        } else if (swap0 != swap1) {
          const auto patternMask = triplicate16(getTwoSubsetPattern(pat));
          packedWeights ^= swap1 ? patternMask : (patternMask ^ 0xFFFFFFFFFFFF);
        }

        packedWeights = reverse64(packedWeights);

        // ASTC Mode 83, 2 subsets, CEM 8, 29-bit header
        r0 = (packedEndpoints << 29) | (getTwoSubsetsPatternIndex(pat) << 13) | 0x10000853;
        r1 = packedWeights | (packedEndpoints >> 35);
      }
      break;
    case 3:
      {
        const auto pat = (uint)(q0 >> 20) & 0xF;
        if (pat > 10) {
          r0 = voidExtent;
          r1 = errorColor;
          break;
        }

        // Four trits (18 values), 3 * 8 + 5 bits
        const auto et0 = unpackTrits((uint)(q0 >> 24) & 0xFF);
        const auto et1 = unpackTrits((uint)(q0 >> 32) & 0xFF);
        const auto et2 = unpackTrits((uint)(q0 >> 40) & 0xFF);
        const auto et3 = unpackTrits((uint)(q0 >> 48) & 0x1F);

        // 2-bit endpoints
        const auto rl0 = (uint)(q0 >> 53) & 0x3;
        const auto rh0 = (uint)(q0 >> 55) & 0x3;
        const auto gl0 = (uint)(q0 >> 57) & 0x3;
        const auto gh0 = (uint)(q0 >> 59) & 0x3;
        const auto bl0 = (uint)(q0 >> 61) & 0x3;
        const auto bh0 = ((uint)(q0 >> 63) & 0x1) | ((uint)(q1 << 1) & 0x2);
        const auto rl1 = (uint)(q1 >> 1) & 0x3;
        const auto rh1 = (uint)(q1 >> 3) & 0x3;
        const auto gl1 = (uint)(q1 >> 5) & 0x3;
        const auto gh1 = (uint)(q1 >> 7) & 0x3;
        const auto bl1 = (uint)(q1 >> 9) & 0x3;
        const auto bh1 = (uint)(q1 >> 11) & 0x3;
        const auto rl2 = (uint)(q1 >> 13) & 0x3;
        const auto rh2 = (uint)(q1 >> 15) & 0x3;
        const auto gl2 = (uint)(q1 >> 17) & 0x3;
        const auto gh2 = (uint)(q1 >> 19) & 0x3;
        const auto bl2 = (uint)(q1 >> 21) & 0x3;
        const auto bh2 = (uint)(q1 >> 23) & 0x3;

        const auto anchorL = getThreeSubsetAnchorL(pat);
        const auto anchorH = getThreeSubsetAnchorH(pat);

        const auto lMask = (0xFFFFFFFF << ((anchorL << 1) | 1)) ^ 0xFFFFFFFC;
        const auto mMask = ~(((1 << ((anchorL << 1) + 2)) - 1) | (0xFFFFFFFF << ((anchorH << 1) + 1)));
        const auto hMask = 0xFFFFFFFF << ((anchorH << 1) + 2);

        // 2-bit weights, start at 89
        const auto weights = (
          ((uint)(q1 >> 22) & hMask) | ((uint)(q1 >> 23) & mMask) |
          ((uint)(q1 >> 24) & lMask) | ((uint)(q1 >> 25) & 1)
        );

        const auto rl0t = et0 & 3;
        const auto rh0t = (et0 >> 2) & 3;
        const auto gl0t = (et0 >> 4) & 3;
        const auto gh0t = (et0 >> 6) & 3;
        const auto bl0t = et0 >> 8;
        const auto bh0t = et1 & 3;
        const auto rl1t = (et1 >> 2) & 3;
        const auto rh1t = (et1 >> 4) & 3;
        const auto gl1t = (et1 >> 6) & 3;
        const auto gh1t = et1 >> 8;
        const auto bl1t = et2 & 3;
        const auto bh1t = (et2 >> 2) & 3;
        const auto rl2t = (et2 >> 4) & 3;
        const auto rh2t = (et2 >> 6) & 3;
        const auto gl2t = et2 >> 8;
        const auto gh2t = et3 & 3;
        const auto bl2t = (et3 >> 2) & 3;
        const auto bh2t = (et3 >> 4) & 3;

        const auto swap0 = (
          (unq11(rl0, rl0t) + unq11(gl0, gl0t) + unq11(bl0, bl0t)) >
          (unq11(rh0, rh0t) + unq11(gh0, gh0t) + unq11(bh0, bh0t))
        );
        const auto swap1 = (
          (unq11(rl1, rl1t) + unq11(gl1, gl1t) + unq11(bl1, bl1t)) >
          (unq11(rh1, rh1t) + unq11(gh1, gh1t) + unq11(bh1, bh1t))
        );
        const auto swap2 = (
          (unq11(rl2, rl2t) + unq11(gl2, gl2t) + unq11(bl2, bl2t)) >
          (unq11(rh2, rh2t) + unq11(gh2, gh2t) + unq11(bh2, bh2t))
        );
        const auto t0 = packTrits(
          swap0 ? rh0t : rl0t, swap0 ? rl0t : rh0t,
          swap0 ? gh0t : gl0t, swap0 ? gl0t : gh0t,
          swap0 ? bh0t : bl0t);
        const auto t1 = packTrits(
          swap0 ? bl0t : bh0t,
          swap1 ? rh1t : rl1t, swap1 ? rl1t : rh1t,
          swap1 ? gh1t : gl1t, swap1 ? gl1t : gh1t);
        const auto t2 = packTrits(
          swap1 ? bh1t : bl1t, swap1 ? bl1t : bh1t,
          swap2 ? rh2t : rl2t, swap2 ? rl2t : rh2t,
          swap2 ? gh2t : gl2t);
        const auto t3 = packTrits(
          swap2 ? gl2t : gh2t,
          swap2 ? bh2t : bl2t, swap2 ? bl2t : bh2t,
          0, 0);

        // Pack endpoints & weights
        // Packed endpoints do not fit into 64 bits, split as 54 + 11
        const auto packedBits0 =
          ((ulong)interleaveBits2T(
            swap0 ? rh0 : rl0, swap0 ? rl0 : rh0,
            swap0 ? gh0 : gl0, swap0 ? gl0 : gh0,
            swap0 ? bh0 : bl0)) |
          ((ulong)interleaveBits2T(
            swap0 ? bl0 : bh0,
            swap1 ? rh1 : rl1, swap1 ? rl1 : rh1,
            swap1 ? gh1 : gl1, swap1 ? gl1 : gh1) << 18) |
          ((ulong)interleaveBits2T(
            swap1 ? bh1 : bl1, swap1 ? bl1 : bh1,
            swap2 ? rh2 : rl2, swap2 ? rl2 : rh2,
            swap2 ? gh2 : gl2) << 36);
        const auto packedBits1 =
          interleaveBits2T(
            swap2 ? gl2 : gh2,
            swap2 ? bh2 : bl2, swap2 ? bl2 : bh2,
            0, 0);
        const auto packedTrits0 =
          ((ulong)interleaveTrits2(t2) << 36) |
          ((ulong)interleaveTrits2(t1) << 18) |
          ((ulong)interleaveTrits2(t0) <<  0);
        const auto packedTrits1 = interleaveTrits2(t3);
        const auto packedEndpoints0 = packedBits0 | packedTrits0;
        const auto packedEndpoints1 = packedBits1 | packedTrits1;

        auto packedWeights = weights;
        if (swap0 && swap1 && swap2) {
          packedWeights = ~packedWeights;
        } else if (swap0 || swap1 || swap2) {
          const auto pattern = getThreeSubsetPattern(pat);
          const auto patternMask1 = duplicate16(pattern & 0xFFFF);
          const auto patternMask2 = duplicate16(pattern >> 16);
          const auto patternMask0 = 0xFFFFFFFF ^ (patternMask1 | patternMask2);
          packedWeights ^=
            (swap0 ? patternMask0 : 0) |
            (swap1 ? patternMask1 : 0) |
            (swap2 ? patternMask2 : 0);
        }

        packedWeights = reverse32(packedWeights);

        // ASTC Mode 66, 3 subsets, CEM 8, 29-bit header
        r0 = (packedEndpoints0 << 29) | (getThreeSubsetsPatternIndex(pat) << 13) | 0x10001042;
        r1 = ((ulong)packedWeights << 32) | (packedEndpoints1 << 19) | (packedEndpoints0 >> 35);
      }
      break;
    case 7:
      {
        const auto pat = (uint)(q0 >> 20) & 0x1F;
        if (pat > (mode4 ? 29 : 18)) {
          r0 = voidExtent;
          r1 = errorColor;
          break;
        }

        // Four quints (12 values), 4 * 7 bits
        const auto eq0 = unpackQuints((uint)(q0 >> 25) & 0x7F);
        const auto eq1 = unpackQuints((uint)(q0 >> 32) & 0x7F);
        const auto eq2 = unpackQuints((uint)(q0 >> 39) & 0x7F);
        const auto eq3 = unpackQuints((uint)(q0 >> 46) & 0x7F);

        // 3-bit endpoints
        const auto rl0 = (uint)(q0 >> 53) & 0x7;
        const auto rh0 = (uint)(q0 >> 56) & 0x7;
        const auto gl0 = (uint)(q0 >> 59) & 0x7;
        const auto gh0 = ((uint)(q0 >> 62) & 0x3) | ((uint)(q1 << 2) & 0x4);
        const auto bl0 = (uint)(q1 >> 1) & 0x7;
        const auto bh0 = (uint)(q1 >> 4) & 0x7;
        const auto rl1 = (uint)(q1 >> 7) & 0x7;
        const auto rh1 = (uint)(q1 >> 10) & 0x7;
        const auto gl1 = (uint)(q1 >> 13) & 0x7;
        const auto gh1 = (uint)(q1 >> 16) & 0x7;
        const auto bl1 = (uint)(q1 >> 19) & 0x7;
        const auto bh1 = (uint)(q1 >> 22) & 0x7;

        // Anchor bits location depends on the pattern index
        const auto anchor = mode4 ? getTwoSubsetAnchor(pat) : getTwoSubsetAnchorForModeIndex7(pat);
        const auto loMask = (0xFFFFFFFF << ((anchor << 1) | 1)) ^ 0xFFFFFFFC;
        const auto hiMask = 0xFFFFFFFF << ((anchor << 1) + 2);

        // 2-bit weights, start at 89
        const auto weights = (uint)(((q1 >> 23) & hiMask) | ((q1 >> 24) & loMask) | ((q1 >> 25) & 1));

        const auto rl0q = eq0 & 7;
        const auto rh0q = (eq0 >> 4) & 7;
        const auto gl0q = eq0 >> 8;
        const auto gh0q = eq1 & 7;
        const auto bl0q = (eq1 >> 4) & 7;
        const auto bh0q = eq1 >> 8;
        const auto rl1q = eq2 & 7;
        const auto rh1q = (eq2 >> 4) & 7;
        const auto gl1q = eq2 >> 8;
        const auto gh1q = eq3 & 7;
        const auto bl1q = (eq3 >> 4) & 7;
        const auto bh1q = eq3 >> 8;

        const auto swap0 = (
          (unq39(rl0, rl0q) + unq39(gl0, gl0q) + unq39(bl0, bl0q)) >
          (unq39(rh0, rh0q) + unq39(gh0, gh0q) + unq39(bh0, bh0q))
        );
        const auto swap1 = (
          (unq39(rl1, rl1q) + unq39(gl1, gl1q) + unq39(bl1, bl1q)) >
          (unq39(rh1, rh1q) + unq39(gh1, gh1q) + unq39(bh1, bh1q))
        );

        const auto qu0 = packQuints(
          swap0 ? rh0q : rl0q, swap0 ? rl0q : rh0q, swap0 ? gh0q : gl0q);
        const auto qu1 = packQuints(
          swap0 ? gl0q : gh0q, swap0 ? bh0q : bl0q, swap0 ? bl0q : bh0q);
        const auto qu2 = packQuints(
          swap1 ? rh1q : rl1q, swap1 ? rl1q : rh1q, swap1 ? gh1q : gl1q);
        const auto qu3 = packQuints(
          swap1 ? gl1q : gh1q, swap1 ? bh1q : bl1q, swap1 ? bl1q : bh1q);
        const auto packedQuints = (
          ((ulong)((interleaveQuints3(qu3) << 16) | interleaveQuints3(qu2)) << 32) |
          ((ulong)((interleaveQuints3(qu1) << 16) | interleaveQuints3(qu0)) <<  0)
        );
        const auto packedBits =
          ((ulong)interleaveBits3Qx2(
            swap0 ? rh0 : rl0, swap0 ? rl0 : rh0,
            swap0 ? gh0 : gl0, swap0 ? gl0 : gh0,
            swap0 ? bh0 : bl0, swap0 ? bl0 : bh0)) |
          ((ulong)interleaveBits3Qx2(
            swap1 ? rh1 : rl1, swap1 ? rl1 : rh1,
            swap1 ? gh1 : gl1, swap1 ? gl1 : gh1,
            swap1 ? bh1 : bl1, swap1 ? bl1 : bh1) << 32);
        const auto packedEndpoints = packedQuints | packedBits;

        auto packedWeights = weights;
        if (swap0 && swap1) {
          packedWeights ^= 0xFFFFFFFF;
        } else if (swap0 != swap1) {
          const auto patternMask = duplicate16(mode4 ? getTwoSubsetPattern(pat) : getTwoSubsetPatternForModeIndex7(pat));
          packedWeights ^= swap1 ? patternMask : ~patternMask;
        }

        packedWeights = reverse32(packedWeights);

        // ASTC Mode 66, 2 subsets, CEM 8, 29-bit header
        r0 = ((mode4 ? getTwoSubsetsPatternIndex(pat) : getTwoSubsetsPatternIndexForModeIndex7(pat)) << 13) | (packedEndpoints << 29) | 0x10000842;
        r1 = ((ulong)packedWeights << 32) | (packedEndpoints >> 35);
      }
      break;
    case 5:
      {
        // 8-bit endpoints
        const auto rl0 = (uint)(q0 >> 20) & 0xFF;
        const auto rh0 = (uint)(q0 >> 28) & 0xFF;
        const auto gl0 = (uint)(q0 >> 36) & 0xFF;
        const auto gh0 = (uint)(q0 >> 44) & 0xFF;
        const auto bl0 = (uint)(q0 >> 52) & 0xFF;
        const auto bh0 = ((uint)(q0 >> 60) & 0x0F) | ((uint)(q1 << 4) & 0xF0);

        // 3-bit weights, start at 68
        const auto weights = ((q1 >> 3) & 0xFFFFFFFFFFF8) | ((q1 >> 4) & 3);

        // Check blue contraction and pack endpoints & weights
        const auto swap = (rl0 + gl0 + bl0) > (rh0 + gh0 + bh0);
        const auto packedEndpoints = (
          (packRGBAz8(rh0, gh0, bh0, 0) << (swap ? 0 : 8)) |
          (packRGBAz8(rl0, gl0, bl0, 0) << (swap ? 8 : 0))
        );

        const auto packedWeights = reverse64(swap ? (~weights & 0xFFFFFFFFFFFF) : weights);

        // ASTC Mode 83, CEM 8, 17-bit header
        r0 = (packedEndpoints << 17) | 0x10053;
        r1 = packedWeights | (packedEndpoints >> 47);
      }
      break;
    case 6:
      {
        const auto compSel = (uint)(q0 >> 20) & 0x3;

        // Two quints (6 values), 2 * 7 bits
        const auto eq0 = unpackQuints((uint)(q0 >> 22) & 0x7F);
        const auto eq1 = unpackQuints((uint)(q0 >> 29) & 0x7F);

        // 5-bit endpoints
        const auto rl0 = (uint)(q0 >> 36) & 0x1F;
        const auto rh0 = (uint)(q0 >> 41) & 0x1F;
        const auto gl0 = (uint)(q0 >> 46) & 0x1F;
        const auto gh0 = (uint)(q0 >> 51) & 0x1F;
        const auto bl0 = (uint)(q0 >> 56) & 0x1F;
        const auto bh0 = ((uint)(q0 >> 61) & 0x7) | ((uint)(q1 << 3) & 0x18);

        // 2-bit weights, start at 66
        const auto weights = (q1 & 0xFFFFFFFFFFFFFFF0) | ((q1 >> 1) & 4) | ((q1 >> 2) & 1);

        const auto rl0q = eq0 & 7;
        const auto rh0q = (eq0 >> 4) & 7;
        const auto gl0q = eq0 >> 8;
        const auto gh0q = eq1 & 7;
        const auto bl0q = (eq1 >> 4) & 7;
        const auto bh0q = eq1 >> 8;

        const auto swap = (
          (unq159(rl0, rl0q) + unq159(gl0, gl0q) + unq159(bl0, bl0q)) >
          (unq159(rh0, rh0q) + unq159(gh0, gh0q) + unq159(bh0, bh0q))
        );

        const auto qu0 = packQuints(
          swap ? rh0q : rl0q,
          swap ? rl0q : rh0q,
          swap ? gh0q : gl0q);
        const auto qu1 = packQuints(
          swap ? gl0q : gh0q,
          swap ? bh0q : bl0q,
          swap ? bl0q : bh0q);

        // Pack endpoints & weights
        const auto packedBits = interleaveBits5Qx2(
          swap ? rh0 : rl0, swap ? rl0 : rh0,
          swap ? gh0 : gl0, swap ? gl0 : gh0,
          swap ? bh0 : bl0, swap ? bl0 : bh0);
        const auto packedQuints = ((ulong)interleaveQuints5(qu1) << 22) | interleaveQuints5(qu0);
        const auto packedEndpoints = packedBits | packedQuints;
        const auto packedWeights = reverse64(swap ? ~weights : weights);

        // ASTC Mode 1090 (Dp), CEM 8, 17-bit header
        r0 = ((ulong)compSel << 62) | (packedEndpoints << 17) | 0x10442;
        r1 = packedWeights;
      }
      break;
    case 8:
      {
        const auto r = (uint)(q0 >>  5) & 0xFF;
        const auto g = (uint)(q0 >> 13) & 0xFF;
        const auto b = (uint)(q0 >> 21) & 0xFF;
        const auto a = (uint)(q0 >> 29) & 0xFF;

        r0 = voidExtent;
        r1 = (0x101000000000000 * a) | (0x10100000000 * b) | (0x1010000 * g) | (0x101 * r);
      }
      break;
    case 9:
      {
        const auto pat = (uint)(q0 >> 28) & 0x1F;
        if (pat > 29) {
          r0 = voidExtent;
          r1 = errorColor;
          break;
        }

        // 4-bit endpoints
        const auto rl0 = (uint)(q0 >> 33) & 0xF;
        const auto rh0 = (uint)(q0 >> 37) & 0xF;
        const auto gl0 = (uint)(q0 >> 41) & 0xF;
        const auto gh0 = (uint)(q0 >> 45) & 0xF;
        const auto bl0 = (uint)(q0 >> 49) & 0xF;
        const auto bh0 = (uint)(q0 >> 53) & 0xF;
        const auto al0 = (uint)(q0 >> 57) & 0xF;
        const auto ah0 = ((uint)(q0 >> 61) & 0x7) | ((uint)(q1 << 3) & 0x8);
        const auto rl1 = (uint)(q1 >> 1) & 0xF;
        const auto rh1 = (uint)(q1 >> 5) & 0xF;
        const auto gl1 = (uint)(q1 >> 9) & 0xF;
        const auto gh1 = (uint)(q1 >> 13) & 0xF;
        const auto bl1 = (uint)(q1 >> 17) & 0xF;
        const auto bh1 = (uint)(q1 >> 21) & 0xF;
        const auto al1 = (uint)(q1 >> 25) & 0xF;
        const auto ah1 = (uint)(q1 >> 29) & 0xF;

        // Anchor bits location depends on the pattern index
        const auto anchor = getTwoSubsetAnchor(pat);
        const auto loMask = (0xFFFFFFFF << ((anchor << 1) | 1)) ^ 0xFFFFFFFC;
        const auto hiMask = 0xFFFFFFFF << ((anchor << 1) + 2);

        // 2-bit weights, start at 97
        const auto weights = (uint)(((q1 >> 31) & hiMask) | ((q1 >> 32) & loMask) | ((q1 >> 33) & 1));

        // Check blue contraction and pack endpoints & weights
        const auto swap0 = (rl0 + gl0 + bl0) > (rh0 + gh0 + bh0);
        const auto swap1 = (rl1 + gl1 + bl1) > (rh1 + gh1 + bh1);
        const auto packedEndpoints0 = (
          (packRGBAz4(rh0, gh0, bh0, ah0) << (swap0 ? 0 : 4)) |
          (packRGBAz4(rl0, gl0, bl0, al0) << (swap0 ? 4 : 0))
        );
        const auto packedEndpoints1 = (
          (packRGBAz4(rh1, gh1, bh1, ah1) << (swap1 ? 0 : 4)) |
          (packRGBAz4(rl1, gl1, bl1, al1) << (swap1 ? 4 : 0))
        );
        const auto packedEndpoints = ((ulong)packedEndpoints1 << 32) | (ulong)packedEndpoints0;

        auto packedWeights = weights;
        if (swap0 && swap1) {
          packedWeights ^= 0xFFFFFFFF;
        } else if (swap0 != swap1) {
          const auto patternMask = duplicate16(getTwoSubsetPattern(pat));
          packedWeights ^= swap1 ? patternMask : (patternMask ^ 0xFFFFFFFF);
        }
        packedWeights = reverse32(packedWeights);

        // ASTC Mode 66, 2 subsets, CEM 12, 29-bit header
        r0 = (packedEndpoints << 29) | (getTwoSubsetsPatternIndex(pat) << 13) | 0x18000842;
        r1 = ((ulong)packedWeights << 32) | (packedEndpoints >> 35);
      }
      break;
    case 10:
      {
        // Two trits (8 values), 8 + 5 bits
        const auto et0 = unpackTrits((uint)(q0 >> 20) & 0xFF);
        const auto et1 = unpackTrits((uint)(q0 >> 28) & 0x1F);

        // 4-bit endpoints
        const auto rl0 = (uint)(q0 >> 33) & 0xF;
        const auto rh0 = (uint)(q0 >> 37) & 0xF;
        const auto gl0 = (uint)(q0 >> 41) & 0xF;
        const auto gh0 = (uint)(q0 >> 45) & 0xF;
        const auto bl0 = (uint)(q0 >> 49) & 0xF;
        const auto bh0 = (uint)(q0 >> 53) & 0xF;
        const auto al0 = (uint)(q0 >> 57) & 0xF;
        const auto ah0 = ((uint)(q0 >> 61) & 0x7) | ((uint)(q1 << 3) & 0x8);

        // 4-bit weights, start at 65
        const auto weights = (q1 & 0xFFFFFFFFFFFFFFF0) | ((q1 >> 1) & 7);

        const auto rl0t = et0 & 3;
        const auto rh0t = (et0 >> 2) & 3;
        const auto gl0t = (et0 >> 4) & 3;
        const auto gh0t = (et0 >> 6) & 3;
        const auto bl0t = et0 >> 8;
        const auto bh0t = et1 & 3;
        const auto al0t = (et1 >> 2) & 3;
        const auto ah0t = (et1 >> 4) & 3;

        const auto swap = (
          (unq47(rl0, rl0t) + unq47(gl0, gl0t) + unq47(bl0, bl0t)) >
          (unq47(rh0, rh0t) + unq47(gh0, gh0t) + unq47(bh0, bh0t))
        );

        const auto t0 = packTrits(
          swap ? rh0t : rl0t, swap ? rl0t : rh0t,
          swap ? gh0t : gl0t, swap ? gl0t : gh0t,
          swap ? bh0t : bl0t);
        const auto t1 = packTrits(
          swap ? bl0t : bh0t,
          swap ? ah0t : al0t, swap ? al0t : ah0t,
          0, 0);

        // Pack endpoints & weights
        const auto packedBits = interleaveBits4Tx2(
          swap ? rh0 : rl0, swap ? rl0 : rh0,
          swap ? gh0 : gl0, swap ? gl0 : gh0,
          swap ? bh0 : bl0, swap ? bl0 : bh0,
          swap ? ah0 : al0, swap ? al0 : ah0);
        const auto packedTrits = ((ulong)interleaveTrits4(t1) << 28) | interleaveTrits4(t0);
        const auto packedEndpoints = packedBits | packedTrits;
        const auto packedWeights = reverse64(swap ? ~weights : weights);

        // ASTC Mode 578, CEM 12, 17-bit header
        r0 = (packedEndpoints << 17) | 0x18242;
        r1 = packedWeights;
      }
      break;
    case 11:
      {
        const auto compSel = (uint)(q0 >> 19) & 0x3;

        // Two trits (8 values), 8 + 5 bits
        const auto et0 = unpackTrits((uint)(q0 >> 21) & 0xFF);
        const auto et1 = unpackTrits((uint)(q0 >> 29) & 0x1F);

        // 4-bit endpoints
        const auto rl0 = (uint)(q0 >> 34) & 0xF;
        const auto rh0 = (uint)(q0 >> 38) & 0xF;
        const auto gl0 = (uint)(q0 >> 42) & 0xF;
        const auto gh0 = (uint)(q0 >> 46) & 0xF;
        const auto bl0 = (uint)(q0 >> 50) & 0xF;
        const auto bh0 = (uint)(q0 >> 54) & 0xF;
        const auto al0 = (uint)(q0 >> 58) & 0xF;
        const auto ah0 = ((uint)(q0 >> 62) & 0x3) | ((uint)(q1 << 2) & 0xC);

        // 2-bit weights, start at 66
        const auto weights = (q1 & 0xFFFFFFFFFFFFFFF0) | ((q1 >> 1) & 4) | ((q1 >> 2) & 1);

        const auto rl0t = et0 & 3;
        const auto rh0t = (et0 >> 2) & 3;
        const auto gl0t = (et0 >> 4) & 3;
        const auto gh0t = (et0 >> 6) & 3;
        const auto bl0t = et0 >> 8;
        const auto bh0t = et1 & 3;
        const auto al0t = (et1 >> 2) & 3;
        const auto ah0t = (et1 >> 4) & 3;

        const auto swap = (
          (unq47(rl0, rl0t) + unq47(gl0, gl0t) + unq47(bl0, bl0t)) >
          (unq47(rh0, rh0t) + unq47(gh0, gh0t) + unq47(bh0, bh0t))
        );

        const auto t0 = packTrits(
          swap ? rh0t : rl0t, swap ? rl0t : rh0t,
          swap ? gh0t : gl0t, swap ? gl0t : gh0t,
          swap ? bh0t : bl0t);
        const auto t1 = packTrits(
          swap ? bl0t : bh0t,
          swap ? ah0t : al0t, swap ? al0t : ah0t,
          0, 0);

        // Pack endpoints & weights
        const auto packedBits = interleaveBits4Tx2(
          swap ? rh0 : rl0, swap ? rl0 : rh0,
          swap ? gh0 : gl0, swap ? gl0 : gh0,
          swap ? bh0 : bl0, swap ? bl0 : bh0,
          swap ? ah0 : al0, swap ? al0 : ah0);
        const auto packedTrits = ((ulong)interleaveTrits4(t1) << 28) | interleaveTrits4(t0);
        const auto packedEndpoints = packedBits | packedTrits;

        const auto packedWeights = reverse64(swap ? ~weights : weights);

        // ASTC Mode 1090 (Dp), CEM 12, 17-bit header
        r0 = ((ulong)compSel << 62) | (packedEndpoints << 17) | 0x18442;
        r1 = packedWeights;
      }
      break;
    case 12:
      {
        // Two trits (8 values), 8 + 5 bits
        const auto et0 = unpackTrits((uint)(q0 >> 20) & 0xFF);
        const auto et1 = unpackTrits((uint)(q0 >> 28) & 0x1F);

        // 6-bit endpoints
        const auto rl0 = (uint)(q0 >> 33) & 0x3F;
        const auto rh0 = (uint)(q0 >> 39) & 0x3F;
        const auto gl0 = (uint)(q0 >> 45) & 0x3F;
        const auto gh0 = (uint)(q0 >> 51) & 0x3F;
        const auto bl0 = (uint)(q0 >> 57) & 0x3F;
        const auto bh0 = ((uint)(q0 >> 63) & 0x1) | ((uint)(q1 << 1) & 0x3E);
        const auto al0 = (uint)(q1 >>  5) & 0x3F;
        const auto ah0 = (uint)(q1 >> 11) & 0x3F;

        // 3-bit weights, start at 81
        const auto weights = ((q1 >> 16) & 0xFFFFFFFFFFF8) | ((q1 >> 17) & 3);

        const auto rl0t = et0 & 3;
        const auto rh0t = (et0 >> 2) & 3;
        const auto gl0t = (et0 >> 4) & 3;
        const auto gh0t = (et0 >> 6) & 3;
        const auto bl0t = et0 >> 8;
        const auto bh0t = et1 & 3;
        const auto al0t = (et1 >> 2) & 3;
        const auto ah0t = (et1 >> 4) & 3;

        const auto swap = (
          (unq191(rl0, rl0t) + unq191(gl0, gl0t) + unq191(bl0, bl0t)) >
          (unq191(rh0, rh0t) + unq191(gh0, gh0t) + unq191(bh0, bh0t))
        );

        const auto t0 = packTrits(
          swap ? rh0t : rl0t, swap ? rl0t : rh0t,
          swap ? gh0t : gl0t, swap ? gl0t : gh0t,
          swap ? bh0t : bl0t);
        const auto t1 = packTrits(
          swap ? bl0t : bh0t,
          swap ? ah0t : al0t, swap ? al0t : ah0t,
          0, 0);

        // Pack endpoints & weights
        const auto packedBits = interleaveBits6Tx2(
          swap ? rh0 : rl0, swap ? rl0 : rh0,
          swap ? gh0 : gl0, swap ? gl0 : gh0,
          swap ? bh0 : bl0, swap ? bl0 : bh0,
          swap ? ah0 : al0, swap ? al0 : ah0);
        const auto packedTrits = (interleaveTrits6(t1) << 38) | interleaveTrits6(t0);
        const auto packedEndpoints = packedBits | packedTrits;
        const auto packedWeights = reverse64(swap ? weights ^ 0xFFFFFFFFFFFF : weights);

        // ASTC Mode 83, CEM 12, 17-bit header
        r0 = (packedEndpoints << 17) | 0x18053;
        r1 = packedWeights | (packedEndpoints >> 47);
      }
      break;
    case 13:
      {
        const auto compSel = (uint)(q0 >> 28) & 0x3;

        // 8-bit endpoints
        const auto rl0 = (uint)(q0 >> 30) & 0xFF;
        const auto rh0 = (uint)(q0 >> 38) & 0xFF;
        const auto gl0 = (uint)(q0 >> 46) & 0xFF;
        const auto gh0 = (uint)(q0 >> 54) & 0xFF;
        const auto bl0 = ((uint)(q0 >> 62) & 0x03) | ((uint)(q1 << 2) & 0xFC);
        const auto bh0 = (uint)(q1 >> 6) & 0xFF;
        const auto al0 = (uint)(q1 >> 14) & 0xFF;
        const auto ah0 = (uint)(q1 >> 22) & 0xFF;

        // 1-bit weights, start at 94
        const auto weights = (uint)((q1 >> 28) & 0xFFFFFFFC);

        // Check blue contraction and pack endpoints & weights
        const auto swap = (rl0 + gl0 + bl0) > (rh0 + gh0 + bh0);
        const auto packedEndpoints = (
          (packRGBAz8(rh0, gh0, bh0, ah0) << (swap ? 0 : 8)) |
          (packRGBAz8(rl0, gl0, bl0, al0) << (swap ? 8 : 0))
        );

        const auto packedWeights = reverse32(swap ? ~weights : weights);

        // ASTC Mode 1089 (Dp), CEM 12, 17-bit header
        r0 = (packedEndpoints << 17) | 0x18441;
        r1 = ((ulong)packedWeights << 32) | ((ulong)compSel << 30) | (packedEndpoints >> 47);
      }
      break;
    case 14:
      {
        // 8-bit endpoints
        const auto rl0 = (uint)(q0 >> 28) & 0xFF;
        const auto rh0 = (uint)(q0 >> 36) & 0xFF;
        const auto gl0 = (uint)(q0 >> 44) & 0xFF;
        const auto gh0 = (uint)(q0 >> 52) & 0xFF;
        const auto bl0 = ((uint)(q0 >> 60) & 0xF) | ((uint)(q1 << 4) & 0xF0);
        const auto bh0 = (uint)(q1 >>  4) & 0xFF;
        const auto al0 = (uint)(q1 >> 12) & 0xFF;
        const auto ah0 = (uint)(q1 >> 20) & 0xFF;

        // 2-bit weights, start at 92
        const auto weights = (uint)(((q1 >> 27) & 0xFFFFFFFC) | ((q1 >> 28) & 1));

        // Check blue contraction and pack endpoints & weights
        const auto swap = (rl0 + gl0 + bl0) > (rh0 + gh0 + bh0);
        const auto packedEndpoints = (
          (packRGBAz8(rh0, gh0, bh0, ah0) << (swap ? 0 : 8)) |
          (packRGBAz8(rl0, gl0, bl0, al0) << (swap ? 8 : 0))
        );

        const auto packedWeights = reverse32(swap ? ~weights : weights);

        // ASTC Mode 66, CEM 12, 17-bit header
        r0 = (packedEndpoints << 17) | 0x18042;
        r1 = ((ulong)packedWeights << 32) | (packedEndpoints >> 47);
      }
      break;
    case 15:
      {
        // 8-bit endpoints
        const auto ll0 = (uint)(q0 >> 30) & 0xFF;
        const auto lh0 = (uint)(q0 >> 38) & 0xFF;
        const auto al0 = (uint)(q0 >> 46) & 0xFF;
        const auto ah0 = (uint)(q0 >> 54) & 0xFF;

        // 4-bit weights, start at 62
        const auto weights = ((q1 << 3) & 0xFFFFFFFFFFFFFFF0) | ((q1 << 2) & 4) | ((q0 >> 62) & 3);

        // Pack endpoints & weights
        const auto packedEndpoints = (
          (packRGBAz8(lh0, ah0, 0, 0) << 8) |
          (packRGBAz8(ll0, al0, 0, 0) << 0)
        );
        const auto packedWeights = reverse64(weights);

        // ASTC Mode 578, CEM 4, 17-bit header
        r0 = (packedEndpoints << 17) | 0x8242;
        r1 = packedWeights;
      }
      break;
    case 16:
      {
        const auto pat = (uint)(q0 >> 29) & 0x1F;
        if (pat > 29) {
          r0 = voidExtent;
          r1 = errorColor;
          break;
        }

        // 8-bit endpoints
        const auto ll0 = (uint)(q0 >> 34) & 0xFF;
        const auto lh0 = (uint)(q0 >> 42) & 0xFF;
        const auto al0 = (uint)(q0 >> 50) & 0xFF;
        const auto ah0 = ((uint)(q0 >> 58) & 0x3F) | ((uint)(q1 << 6) & 0xC0);
        const auto ll1 = (uint)(q1 >>  2) & 0xFF;
        const auto lh1 = (uint)(q1 >> 10) & 0xFF;
        const auto al1 = (uint)(q1 >> 18) & 0xFF;
        const auto ah1 = (uint)(q1 >> 26) & 0xFF;

        // Anchor bits location depends on the pattern index
        const auto anchor = getTwoSubsetAnchor(pat);
        const auto loMask = (0xFFFFFFFF << ((anchor << 1) | 1)) ^ 0xFFFFFFFC;
        const auto hiMask = 0xFFFFFFFF << ((anchor << 1) + 2);

        // 1-bit weights, start at 98
        const auto weights = (uint)(((q1 >> 32) & hiMask) | ((q1 >> 33) & loMask) | ((q1 >> 34) & 1));

        // Pack endpoints & weights
        const auto packedEndpoints = (
          (packRGBAz8(lh0, ah0, lh1, ah1) << 8) |
          (packRGBAz8(ll0, al0, ll1, al1) << 0)
        );
        const auto packedWeights = reverse32(weights);

        // ASTC Mode 66, CEM 4, 29-bit header
        r0 = (packedEndpoints << 29) | (getTwoSubsetsPatternIndex(pat) << 13) | 0x8000842;
        r1 = ((ulong)packedWeights << 32) | (packedEndpoints >> 35);
      }
      break;
    case 17:
      {
        // 8-bit endpoints
        const auto ll0 = (uint)(q0 >> 29) & 0xFF;
        const auto lh0 = (uint)(q0 >> 37) & 0xFF;
        const auto al0 = (uint)(q0 >> 45) & 0xFF;
        const auto ah0 = (uint)(q0 >> 53) & 0xFF;

        // 2-bit weights, start at 61
        const auto weights = (q1 << 5) | ((q0 >> 59) & 16) | ((q0 >> 60) & 4) | ((q0 >> 61) & 1);

        // Pack endpoints & weights
        const auto packedEndpoints = packRGBAz8(ll0, al0, 0, 0) | (packRGBAz8(lh0, ah0, 0, 0) << 8);
        const auto packedWeights = reverse64(weights);

        // ASTC Mode 1090 (Dp), CEM 4, 17-bit header
        r0 = 0xC000000000000000 | (packedEndpoints << 17) | 0x8442;
        r1 = packedWeights;
      }
      break;
    case 18:
      {
        // 5-bit endpoints
        const auto rl0 = (uint)(q0 >> 19) & 0x1F;
        const auto rh0 = (uint)(q0 >> 24) & 0x1F;
        const auto gl0 = (uint)(q0 >> 29) & 0x1F;
        const auto gh0 = (uint)(q0 >> 34) & 0x1F;
        const auto bl0 = (uint)(q0 >> 39) & 0x1F;
        const auto bh0 = (uint)(q0 >> 44) & 0x1F;

        // 5-bit weights, start at 49
        // All 16 weights do not fit into a single 64-bit variable,
        // split them as 12.8 (64) + 3.2 (16).
        const auto weightsExtra = (uint)(q1 >> 48) & 0xFFFF;
        const auto weights = (q1 << 16) | ((q0 >> 48) & 0xFFE0) | ((q0 >> 49) & 0xF);

        // Check blue contraction and pack endpoints & weights
        const auto swap = sumUnq31(rl0, gl0, bl0) > sumUnq31(rh0, gh0, bh0);
        const auto packedEndpoints = (
          (packRGBz5(rh0, gh0, bh0) << (swap ? 0 : 5)) |
          (packRGBz5(rl0, gl0, bl0) << (swap ? 5 : 0))
        );

        const auto packedWeights = reverse64(swap ? ~weights : weights);
        const auto packedWeightsExtra = reverse16(swap ? (~weightsExtra & 0xFFFF) : weightsExtra);

        // ASTC Mode 595, CEM 8, 17-bit header
        r0 = ((ulong)packedWeightsExtra << 48) | ((ulong)packedEndpoints << 17) | 0x10253;
        r1 = packedWeights;
      }
      break;
    default:
      r0 = voidExtent;
      r1 = errorColor;
      break;
  }
  return ulong2(r0, r1);
}

struct BlockBatch {
    device ulong2 *blocks;
    uint count;
};

kernel void convertUASTC(constant BlockBatch &batch [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    if (i >= batch.count) return;
    ulong2 source = batch.blocks[i];
    batch.blocks[i] = repackASTC(source.x, source.y);
}
