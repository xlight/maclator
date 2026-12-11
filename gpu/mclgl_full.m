// mclgl_full.m — Path B full shim: CGImage overlay (path A) + CGL interpose (path B)
// combined. Built from mclgl.m + mclgl_cgl.m when ANGLE is ready.
//
// This file documents the merge plan:
//   1. Compile mclgl.m (CGImage overlay shim) — DONE, works standalone.
//   2. Add mclgl_cgl.m CFBundle interpose + ANGLE loader — scaffold in mclgl_cgl.m.
//   3. Build: clang -arch arm64 -dynamiclib mclgl.m mclgl_cgl.m -o libmclgl.dylib
//   4. Set MACLATOR_ANGLE_DIR to ANGLE out dir.
//
// The CFBundle interpose will redirect CGL* symbols to ANGLE libEGL — the guest then
// renders via ANGLE-on-Metal (GPU accelerated), and the broken Apple CGL upload path
// is bypassed entirely.

// (placeholder — actual merged implementation lands when ANGLE build completes)
