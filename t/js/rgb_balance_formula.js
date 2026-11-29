/*
 * rgb_balance_formula.test.js — characterization suite for the RGB balance
 * formulas in usr/share/PGenerator/webui-app.js.
 *
 * Purpose: pin the CURRENT behavior of rgbBalance*, meterPerceptualRgbBalanceGain,
 * meterBalanceTargetRow and ynToLstar so that later edits to the source are
 * deliberate. This is a characterization suite — pins behavior of rgbBalance*
 * in webui-app.js; if it fails after editing the source, the edit changed
 * balance math intentionally only.
 *
 * How it works: the harness reads webui-app.js as text, finds each target
 * function by a `^function <name>(` anchor (verified unique via grep at authoring
 * time; re-asserted at runtime), brace-matches its body with a state machine
 * that skips line/block comments, single/double/backtick strings and regex
 * literals, validates each snippet parses via new Function(), then evaluates
 * all snippets in a sandbox with stubs for every collaborator they call.
 * No line numbers are hard-coded. No repo source file is modified.
 *
 * Run:  node t/js/rgb_balance_formula.js   (raw JSON)
 *        prove t/rgb_balance_formula.t            (TAP via perl wrapper)
 * Requires: Node 22+, no npm dependencies.
 */
'use strict';
const fs = require('fs');
const path = require('path');

const SRC_PATH = path.join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-app.js');

// ---------------------------------------------------------------------------
// Extraction
// ---------------------------------------------------------------------------
const FN_NAMES = [
  'ynToLstar',
  'meterRgbBalanceFormula',
  'meterPerceptualRgbBalanceGain',
  'meterBalanceTargetRow',
  'rgbBalanceLstar',
  'rgbBalancePerceptual',
  'rgbBalanceAbsolute',
  'rgbBalanceHCFR',
  'rgbBalance',
  'meterRgbBalancePlotKey',
  'meterRgbBalancePlotIdentity',
  'meterRgbBalanceNoiseFloor',
  'meterRgbBalanceNoiseFloorMode',
  'meterRgbBalanceNoiseFloorActive',
  'meterRgbBalanceNoiseFloorAnnotationLive',
  'meterFormatNoiseFloorValue',
  'meterNoiseHistoryStore',
  'meterSyncNoiseAnalysisContext',
  'meterNoiseAnalysisContextString',
  'meterNoiseSampleDeviation',
  'meterStepNoiseKey',
  'meterRecordReadingNoise',
  'meterReplaceReadings',
  'meterRebuildReadingsIndex',
  'meterStepNoiseSigma',
  'meterEmpiricalNoiseFloorFor',
  'meterNoiseFloorSourceNote',
  'meterUpdateNoiseFloorModeStatus',
  'meterInvalidateStepNoise',
  'meterInvalidateAllStepNoise',
  'meterLgTrimKeyAffectsPatch',
  'meterRgbBalanceEffectiveNoiseFloor',
  'meterRgbBalanceOffScaleDir',
  'meterRgbBalanceWithinNoise',
  'meterRgbBalanceNoiseFloorApplies',
  'meterUpdateNoiseFloorControlAvailability',
  'meterOnRgbBalanceNoiseFloorClear',
  'meterCommitRgbBalanceNoiseFloorInput',
  'meterOnRgbBalanceNoiseFloorChange',
  'meterSwitchToPerceptualRgbBalance',
  'meterApplyNoiseFloorPreset',
  'meterRgbDeltasForLive',
];

function extractFunction(src, name) {
  const re = new RegExp('^function\\s+' + name + '\\s*\\(', 'm');
  const m = re.exec(src);
  if (!m) throw new Error('anchor not found for function ' + name);
  // exactly one anchor expected — guard against ambiguous extraction
  const second = new RegExp('^function\\s+' + name + '\\s*\\(', 'gm');
  let count = 0;
  while (second.exec(src) !== null) count++;
  if (count !== 1) throw new Error('ambiguous anchors for function ' + name + ' (' + count + ')');

  let i = m.index;
  const n = src.length;
  let depth = 0, started = false, state = null, lastSig = '';
  for (; i < n; i++) {
    const c = src[i];
    switch (state) {
      case 'lc': if (c === '\n') state = null; continue;
      case 'bc': if (c === '*' && src[i + 1] === '/') { state = null; i++; } continue;
      case 'sq': if (c === '\\') { i++; continue; } if (c === "'") state = null; continue;
      case 'dq': if (c === '\\') { i++; continue; } if (c === '"') state = null; continue;
      case 'bt': if (c === '\\') { i++; continue; } if (c === '`') state = null; continue;
      case 're':
        if (c === '\\') { i++; continue; }
        if (c === '[') state = 'recls';
        else if (c === '/') state = null;
        continue;
      case 'recls':
        if (c === '\\') { i++; continue; }
        if (c === ']') state = 're';
        continue;
    }
    if (c === '/' && src[i + 1] === '/') { state = 'lc'; continue; }
    if (c === '/' && src[i + 1] === '*') { state = 'bc'; continue; }
    if (c === "'") { state = 'sq'; lastSig = c; continue; }
    if (c === '"') { state = 'dq'; lastSig = c; continue; }
    if (c === '`') { state = 'bt'; lastSig = c; continue; }
    if (c === '/') {
      // regex literal only where a value is expected; elsewhere it is division
      if (/[A-Za-z0-9_$)\]]/.test(lastSig)) { lastSig = c; continue; }
      state = 're'; lastSig = c; continue;
    }
    if (c === '{') { depth++; started = true; lastSig = c; continue; }
    if (c === '}') {
      depth--; lastSig = c;
      if (started && depth === 0) return src.slice(m.index, i + 1);
      continue;
    }
    if (!/\s/.test(c)) lastSig = c;
  }
  throw new Error('unbalanced braces extracting ' + name);
}

const srcText = fs.readFileSync(SRC_PATH, 'utf8');
const snippets = FN_NAMES.map((name) => {
  const snip = extractFunction(srcText, name);
  // every snippet must parse standalone; guards brace-matcher correctness
  try { new Function(snip); } catch (e) {
    throw new Error('extracted snippet for ' + name + ' does not parse: ' + e.message);
  }
  if (!snip.startsWith('function ' + name)) {
    throw new Error('extracted snippet for ' + name + ' has wrong anchor text');
  }
  return snip;
});

// ---------------------------------------------------------------------------
// Sandbox: stubs for every collaborator the extracted functions call.
// meterGreyTargetLuminanceForChartPoint is deliberately LEFT UNDEFINED so the
// extraction exercises the real fallback branch (`meterGreyTargetLuminance`),
// which is what a null-returning stub cannot do: rgbBalancePerceptual calls
// it unconditionally with no null check.
// ---------------------------------------------------------------------------
const STUBS = String.raw`
const BT709_XYZ2RGB = [
  [ 3.24096994, -1.53738318, -0.49861076],
  [-0.96924364,  1.87596750,  0.04155506],
  [ 0.05563008, -0.20397697,  1.05697156],
];
// getElementById routes by id: __sel drives meterRgbBalanceFormula,
// __noiseFloor drives the operator-selectable meterRgbBalanceNoiseFloor select.
// Restate the module-level noise-history consts the extracted history
// functions close over (source: webui-app.js — keep all copies in lockstep).
// The let-store too: only functions are brace-extracted, so the module
// state must exist in the sandbox or record's try/catch swallows a
// ReferenceError and every empirical floor silently reads null.
const METER_NOISE_HISTORY_K = 2;
const METER_NOISE_HISTORY_MAX = 12;
// Sub-resolution bound mirror (source: webui-app.js meterEmpiricalNoiseFloorFor).
const METER_NOISE_FLOOR_MIN = 0.01;
let meterNoiseHistory = null;
// meterReplaceReadings/meterRebuildReadingsIndex close over the readings
// array + index vars; the sandbox must own them like the module does.
let meterReadings = [];
let meterReadingsGeneration = 0;
let meterReadingsIndex = new Map();
let meterReadingsIndexSource = null;
let meterReadingsIndexLength = -1;
function meterReadingIndexKeys(reading) {
  const keys = [];
  if (reading && reading.name) keys.push(String(reading.name));
  if (reading && reading.ire != null) keys.push('ire:' + reading.ire);
  return keys;
}
// Floor-input elements get a label stub so meterUpdateNoiseFloorControlAvailability
// can toggle opacity/title on their closest('label').
const document = { getElementById: (id) => {
  if (id === 'meterNoiseFloorMode') {
    return (typeof globalThis.__noiseMode !== 'undefined' && globalThis.__noiseMode) || null;
  }
  if (id === 'meterRgbBalanceNoiseFloor') {
    const el = (typeof globalThis.__noiseFloor !== 'undefined' && globalThis.__noiseFloor) || null;
    if (el && !el.closest) el.closest = () => globalThis.__noiseLabel;
    return el;
  }
  if (id === 'meterRgbBalanceNoiseFloorClear') {
    return (typeof globalThis.__noiseClear !== 'undefined' && globalThis.__noiseClear) || null;
  }
  if (id === 'meterRgbBalanceNoiseFloorHint') {
    return (typeof globalThis.__noiseHint !== 'undefined' && globalThis.__noiseHint) || null;
  }
  if (id === 'meterNoiseFloorModeStatus') {
    return (typeof globalThis.__modeStatus !== 'undefined' && globalThis.__modeStatus) || null;
  }
  // Noise-context fingerprint reads (round 5): Display Type and Meter
  // Profile selects must NOT fall through to __sel (a formula switch would
  // alias into the tech/ccss fingerprint tokens and wipe on unrelated edits).
  if (id === 'meterDisplayType') {
    return (typeof globalThis.__techEl !== 'undefined' && globalThis.__techEl) || null;
  }
  if (id === 'meterCcssProfile') {
    return (typeof globalThis.__ccssEl !== 'undefined' && globalThis.__ccssEl) || null;
  }
  return (typeof globalThis.__sel !== 'undefined' && globalThis.__sel) || null;
} , querySelectorAll: (sel) => {
  if (sel === '.noise-floor-preset') return globalThis.__presetBtns || [];
  return [];
} };
globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
// meterNoiseFloorMode routes to __noiseMode (flat <-> empirical select);
// it must NOT fall through to __sel, or a formula stub value would parse as
// a mode. The source-level noise-history constants are NOT brace-extracted
// with the functions (they are module-level consts), so they are restated in
// STUBS for the sandbox AND mirrored in test scope below; if the source
// values change, all three must change together.
// Collaborators of meterRecordReadingNoise: greyscale/real-measurement gates
// default ON (tests flip them), meterLiveRgbData returns __liveBal verbatim.
globalThis.__recIsGrey = true;
globalThis.__recIsReal = true;
function meterReadingIsGreyscale() { return globalThis.__recIsGrey; }
function meterReadingIsRealMeasurement() { return globalThis.__recIsReal; }
function meterLiveRgbData(rd) {
  // Round 5 (P1 repro): with __realCalc set, run the REAL extracted
  // balance math instead of returning __liveBal, so the gamma-target
  // fabrication is exercised through rgbBalanceLstar rather than a stub
  // (the stub was exactly the blind spot that hid the round-4/5 bug).
  if (globalThis.__realCalc) return rgbBalance(rd, globalThis.__whiteRef, meterGreyRefMode(), globalThis.__blackY || 0);
  return globalThis.__liveBal || null;
}
// Analysis-context tracking (review #22 round 4 P1): the module-level context
// var must exist in the sandbox (only functions are brace-extracted).
let meterNoiseAnalysisContext = null;
function meterStepNameKey(step) { return (step && (step.name || (step.ire != null ? step.ire + '' : ''))) || ''; }
// The real meterOnRgbBalanceNoiseFloorChange (extracted below) delegates its
// redraw to the shared formula-change path; stub that and count invocations
// on globalThis so the test scope can read them.
globalThis.__noiseChangeCalls = 0;
function meterOnRgbBalanceFormulaChange() { globalThis.__noiseChangeCalls++; }
function meterGreyDeltaResult() { return { value: null }; }
// Driven by globalThis.__greyRef so the noise-context test can switch modes
// (default 'relative' matches the historic hardcoded stub).
function meterGreyRefMode() { return globalThis.__greyRef || 'relative'; }
function meterDeltaEForm() { return 'deitp'; }
function meterGrayWorldWeight() { return null; }
function meterReadingXYZ(rd) { return rd ? { X: rd.X, Y: rd.Y, Z: rd.Z } : null; }
function meterResolveGreyRefMode(m) { return m || 'relative'; }
function meterTargetWhitePoint() { return globalThis.__wpOverride || { x: 0.3127, y: 0.3290, X: 0.9505, Y: 1.0, Z: 1.0890 }; } // D65-ish, matches app default
// Round 7 raw-sample re-architecture: record stores RAW readings and sigma
// re-derives deviations through the REAL rgbBalancePerceptual against the
// current reference, so the numerical fixtures drive __whiteRef (neutral at
// 100 nit unless a test overrides it) instead of __liveBal. The balance
// collaborators below are the same ones the __realCalc branch uses.
function meterTargetWhiteLevel() { return globalThis.__targetWhite || { useMeasured: true, value: null }; }
function meterTargetBlackLevel() { return globalThis.__targetBlack || { useMeasured: true, value: null }; }
function meterEffectiveGreyscaleWhiteReference() { return globalThis.__whiteRef || null; }
function meterReadingLuminanceNits(rd) { return rd ? (Number(rd.luminance != null ? rd.luminance : rd.Y) || 0) : 0; }
function meterColorReferenceNits() { return globalThis.__refNits || 100; }
function meterChartBlackLevel() { return globalThis.__blackY || 0; }
function meterGreyTargetPeak(whiteY) {
  // Mirror the real meterGreyTargetPeak: a manual Target White replaces the
  // measured white as the target-curve top (round 6 P1 repro needs this —
  // the fabrication comes from the Lw shift, not the xy change).
  const tw = globalThis.__targetWhite;
  if (tw && !tw.useMeasured && tw.value != null && Number(tw.value) > 0) return Number(tw.value);
  return whiteY;
}
function meterBlackReadingY() { return 0; }
// Fingerprint members resolved from live controls (round 5): gamma dropdown
// selection and the analysis gamut key, both stub-driven.
function meterGreyTargetGammaSelection() { return globalThis.__gammaSel || 'bt1886'; }
function meterAnalysisGamutKey() { return __gamutKey; }
function meterGreyTargetLuminance(ire, Lw, Lb, code) {
  // Lb honored as an offset over [Lb, Lw] (real BT.1886 mapping): identical
  // to the old Lw-only form whenever Lb=0, which every pre-round-6 test uses.
  const b = Number.isFinite(Lb) ? Lb : 0;
  return b + (Lw - b) * Math.pow(Math.max(0, Math.min(1, ire / 100)), globalThis.__targetGammaExp || 2.2); // default gamma 2.2; round-5 tests flip __targetGammaExp to prove the real balance math tracks the gamma target; relative mode rescales target to measured Y, eotf tests assert against this same stub
}
function meterReadingIsPeakHeadroom(rd) { return false; }
function meterAnalysisGamut() { return { xyzToRgb: BT709_XYZ2RGB }; }
function xyzToLinRgb(X, Y, Z, M) { return M.map((r) => r[0] * X + r[1] * Y + r[2] * Z); }
function meterGreyscaleTargetSlotIre(rd) { return (rd && rd.target_ire != null) ? rd.target_ire : (rd && rd.ire); }
function meterChartIsDv() { return false; }
function meterChartIsHdr() { return false; }
let __gamutKey = 'bt709';
function meterActiveGamutKey() { return __gamutKey; }
// Plot-identity builder reads the generation through its cross-file accessor;
// stub it as a settable counter so tests can pin monotonicity semantics too.
globalThis.__generation = 0;
function meterReadingsGenerationValue() { return globalThis.__generation; }
function setGamutKey(g) { const prev = __gamutKey; __gamutKey = g; return prev; }
`;

const sandboxFactory = new Function(
  STUBS + '\n' + snippets.join('\n') + "\n return {" + FN_NAMES.join(', ') + ", setGamutKey};"
);
const S = sandboxFactory();

// ---------------------------------------------------------------------------
// Test infrastructure
// ---------------------------------------------------------------------------
let passed = 0, failed = 0;
// Test-scope mirror of the sandbox/source noise-history constants (see STUBS).
const METER_NOISE_HISTORY_K = 2;
const METER_NOISE_FLOOR_MIN = 0.01;
const results = [];
function test(name, fn) {
  try {
    fn();
    passed++;
    results.push({ name: name, ok: true, msg: '' });
  } catch (e) {
    failed++;
    results.push({ name: name, ok: false, msg: (e && e.message) || String(e) });
  }
}
function assertClose(actual, expected, tol, what) {
  if (!(Math.abs(actual - expected) <= tol)) {
    throw new Error((what || 'value') + ': got ' + actual + ', expected ' + expected + ' ±' + tol);
  }
}
function assert(cond, what) {
  if (!cond) throw new Error(what || 'assertion failed');
}

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------
const WHITE_Y = 200;
// Neutral in the stub's meterTargetWhitePoint ratios (X/Y=0.9505, Z/Y=1.0890):
// perceptual/absolute targets are built from meterTargetWhitePoint(), so this
// is the exactly-balanced measured chromaticity for those modes.
function neutralWP(ire) {
  const Y = WHITE_Y * Math.pow(ire / 100, 2.2);
  return { ire: ire, X: 0.9505 * Y, Y: Y, Z: 1.0890 * Y };
}
const WHITE_REF = { ire: 100, X: 0.9505 * WHITE_Y, Y: WHITE_Y, Z: 1.0890 * WHITE_Y };
// Exact CIE D65 chromaticity (x=0.3127, y=0.3290): the exactly-balanced
// chromaticity for the HCFR unit-Y path under the BT.709 matrix.
function neutralD65(ire) {
  const Y = WHITE_Y * Math.pow(ire / 100, 2.2);
  const x = 0.3127, y = 0.3290;
  return { ire: ire, X: (x / y) * Y, Y: Y, Z: ((1 - x - y) / y) * Y };
}
function setFormula(v) { globalThis.__sel = v; } // v may be null/undefined or {value:...}

// ---------------------------------------------------------------------------
// Round 7 raw-sample fixtures. record() stores RAW readings and sigma
// re-derives each sample's pre-gain deviation through the extracted
// rgbBalancePerceptual against the CURRENT reference. In relative mode the
// target is always the wp chromaticity lifted to the measured Y (the ire
// branch and the no-ire branch coincide there), so with Y === whiteRef.Y the
// deviation reduces to pure chromaticity error against wp — reproduced here
// INDEPENDENTLY of rgbBalanceLstar's control flow (inline BT.709 rows + the
// extracted ynToLstar). The shadow gain cancels (source multiplies then
// divides by bal.gain), which this helper pins implicitly: a missing
// division at 10 IRE would inflate sigma ~13x.
// ---------------------------------------------------------------------------
const FIX_WP = { X: 0.9505, Z: 1.0890 };
const FIX_ROWS = [
  [3.24096994, -1.53738318, -0.49861076],
  [-0.96924364, 1.87596750, 0.04155506],
  [0.05563008, -0.20397697, 1.05697156],
];
function refYNow() {
  const wr = globalThis.__whiteRef;
  const y = wr ? Number(wr.Y) : 0;
  return y > 0 ? y : (Number(globalThis.__refNits) || 0);
}
function neutralRaw(Y) { return { X: FIX_WP.X * Y, Y: Y, Z: FIX_WP.Z * Y }; }
function preGainDev(raw) {
  const refY = refYNow();
  if (!(refY > 0)) return null;
  const mXn = raw.X / refY, mYn = raw.Y / refY, mZn = raw.Z / refY;
  const tXn = FIX_WP.X * mYn, tYn = mYn, tZn = FIX_WP.Z * mYn;
  return FIX_ROWS.map(r =>
    S.ynToLstar(r[0] * mXn + r[1] * mYn + r[2] * mZn) -
    S.ynToLstar(r[0] * tXn + r[1] * tYn + r[2] * tZn));
}
function sampleStdev(list) {
  const mean = list.reduce((a, b) => a + b, 0) / list.length;
  return Math.sqrt(list.reduce((a, b) => a + (b - mean) * (b - mean), 0) / (list.length - 1));
}
// Dominant-channel sigma over raw samples, computed the same way the source
// does (max of per-channel sample stdevs) but from the independent
// preGainDev above.
function expectedSigmaOf(raws) {
  const devs = raws.map(preGainDev);
  return Math.max(...devs[0].map((_, ci) => sampleStdev(devs.map(d => d[ci]))));
}

const IRE_POINTS = [100, 90, 70, 50, 30, 10, 5];

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
test('gain_at_100ire_is_1', () => {
  assert(S.meterPerceptualRgbBalanceGain({ ire: 100 }) === 1, 'gain(100) must be exactly 1');
  assert(S.meterPerceptualRgbBalanceGain({ ire: 120 }) === 1, 'gain(120) clamps to 1');
});

test('gain_capped_at_20', () => {
  assert(S.meterPerceptualRgbBalanceGain({ ire: 0 }) === 20, 'gain(0) must be exactly 20');
  assert(S.meterPerceptualRgbBalanceGain({ ire: -5 }) === 20, 'gain(-5) must be exactly 20');
});

test('gain_monotonic_decreasing', () => {
  const pts = [100, 90, 70, 50, 30, 10, 0];
  const gains = pts.map((ire) => S.meterPerceptualRgbBalanceGain({ ire: ire }));
  for (let i = 1; i < gains.length; i++) {
    assert(gains[i - 1] <= gains[i], 'gain must be non-increasing as IRE decreases: ' + gains.join(','));
  }
  assertClose(gains[4], 1 + 19 * Math.pow(0.7, 4), 1e-9, 'gain(30)');
});

test('balanced_neutral_stays_100_perceptual', () => {
  // Invariant: a perfectly balanced channel is exactly 100 at every IRE,
  // regardless of shadow gain (deviation 0 * gain stays 0).
  for (const ire of IRE_POINTS) {
    const rd = neutralWP(ire);
    setFormula({ value: 'perceptual' });
    const p = S.rgbBalance(rd, WHITE_REF, 'relative', null);
    setFormula({ value: 'absolute' });
    const a = S.rgbBalance(rd, WHITE_REF, 'relative', null);
    for (const [tag, res] of [['perceptual', p], ['absolute', a]]) {
      for (const ch of ['R', 'G', 'B']) {
        assertClose(res[ch], 100, 1e-6, 'ire=' + ire + ' ' + tag + '.' + ch);
      }
    }
  }
});

test('deviation_scales_with_gain_perceptual_vs_absolute', () => {
  // Red-heavy neutral: measured X lifted 2% -> nonzero deviation at low IRE.
  const ire = 10;
  const base = neutralWP(ire);
  const rd = { ire: ire, X: base.X * 1.02, Y: base.Y, Z: base.Z };
  setFormula({ value: 'absolute' });
  const abs = S.rgbBalance(rd, WHITE_REF, 'relative', null);
  setFormula({ value: 'perceptual' });
  const per = S.rgbBalance(rd, WHITE_REF, 'relative', null);
  const gain = S.meterPerceptualRgbBalanceGain(rd); // 1+19*0.9^4 = 13.4659
  assert(Math.abs(abs.R - 100) > 0.05, 'fixture must produce a measurable R deviation, got ' + abs.R);
  for (const ch of ['R', 'G', 'B']) {
    const ratio = (per[ch] - 100) / (abs[ch] - 100);
    assert(Math.abs(ratio / gain - 1) < 1e-9, ch + ': perceptual/absolute deviation ratio ' + ratio + ' != gain ' + gain);
  }
  // absolute dispatch IS rgbBalanceAbsolute: identical results
  const direct = S.rgbBalanceAbsolute(rd, WHITE_REF, 'relative', null);
  assert(JSON.stringify(abs) === JSON.stringify(direct), 'absolute dispatch must equal rgbBalanceAbsolute exactly');
});

test('hcfr_formula_dispatch_differs', () => {
  setFormula({ value: 'hcfr' });
  const rd = neutralD65(50);
  const res = S.rgbBalance(rd, WHITE_REF, 'relative', null);
  for (const ch of ['R', 'G', 'B']) {
    assert(Number.isFinite(res[ch]), 'hcfr ' + ch + ' must be finite, got ' + res[ch]);
    // unit-Y math on exact-D65 neutral is 100 up to BT.709 matrix normalization
    // (residual ~4e-6 on B because the stub white point differs from exact D65
    // by ~5e-5; tolerance widened from 1e-6 for that reason)
    assertClose(res[ch], 100, 1e-4, 'hcfr.' + ch);
  }
  // hcfr must be a genuinely different code path: on the WP-ratio neutral
  // (not exact D65) it does NOT land on exactly 100, unlike perceptual.
  const wpNeutral = S.rgbBalance(neutralWP(50), WHITE_REF, 'relative', null);
  const maxDev = Math.max(
    Math.abs(wpNeutral.R - 100), Math.abs(wpNeutral.G - 100), Math.abs(wpNeutral.B - 100));
  assert(maxDev > 1e-3, 'hcfr on WP-ratio neutral should deviate measurably from 100 (dev=' + maxDev + ')');
});

test('noChroma_at_zero_Y', () => {
  const rd = { ire: 50, X: 0, Y: 0, Z: 0 };
  for (const f of ['perceptual', 'absolute', 'hcfr']) {
    setFormula({ value: f });
    const res = S.rgbBalance(rd, WHITE_REF, 'relative', null);
    assert(res.noChroma === true, f + ' must set noChroma===true on zero-Y, got ' + JSON.stringify(res));
    assert(res.R === 100 && res.G === 100 && res.B === 100, f + ' must report 100/100/100 with noChroma');
  }
});

test('eotf_mode_includes_luminance', () => {
  // Neutral at ire 50 but 10% dimmer than the stub gamma target.
  const ire = 50;
  const Y = WHITE_Y * Math.pow(ire / 100, 2.2) * 0.9;
  const rd = { ire: ire, X: 0.9505 * Y, Y: Y, Z: 1.0890 * Y };
  setFormula({ value: 'absolute' });
  const abs = S.rgbBalance(rd, WHITE_REF, 'eotf', null);
  setFormula({ value: 'perceptual' });
  const per = S.rgbBalance(rd, WHITE_REF, 'eotf', null);
  const gain = 1 + 19 * Math.pow(0.5, 4); // = 2.1875
  assertClose(gain, S.meterPerceptualRgbBalanceGain(rd), 1e-12, 'gain(50)');
  // In chroma-only mode the same reading reads as perfect 100s; eotf must not.
  for (const ch of ['R', 'G', 'B']) {
    assert(abs[ch] < 100, 'absolute eotf ' + ch + ' must be <100 for dim patch, got ' + abs[ch]);
    assert(per[ch] < 100, 'perceptual eotf ' + ch + ' must be <100 for dim patch, got ' + per[ch]);
    const ratio = (100 - per[ch]) / (100 - abs[ch]);
    assert(Math.abs(ratio / gain - 1) < 1e-9, ch + ': eotf deviation ratio ' + ratio + ' != gain ' + gain);
  }
  // All three channels move near-equally on a chroma-neutral dim patch. NOT
  // bit-identical: L* is not linear in linear-RGB, and the B primary sits near
  // the cube-root origin (linear ~0.04 at 50 IRE) where ynToLstar's slope is
  // ~1000x the G channel's, so equal-Y errors land within ~5e-5, not 1e-9.
  assertClose(abs.R, abs.G, 1e-3, 'abs.R vs abs.G (L* slope differs per channel)');
  assertClose(abs.G, abs.B, 1e-4, 'abs.G vs abs.B (L* nonlinearity near B primary)');
});

test('dispatcher_defaults', () => {
  // no <select> in the DOM -> meterRgbBalanceFormula falls back to 'absolute'
  const rd = { ire: 20, X: 0.97 * 0.9505 * WHITE_Y * Math.pow(0.2, 2.2), Y: WHITE_Y * Math.pow(0.2, 2.2), Z: 1.0890 * WHITE_Y * Math.pow(0.2, 2.2) };
  globalThis.__sel = null;
  assert(S.meterRgbBalanceFormula() === 'absolute', 'fallback formula must be absolute');
  const viaDispatch = S.rgbBalance(rd, WHITE_REF, 'relative', null);
  const direct = S.rgbBalanceAbsolute(rd, WHITE_REF, 'relative', null);
  assert(JSON.stringify(viaDispatch) === JSON.stringify(direct), 'null-select dispatch must equal rgbBalanceAbsolute exactly');
  // select present but empty value also falls back to 'absolute'
  globalThis.__sel = { value: '' };
  assert(S.meterRgbBalanceFormula() === 'absolute', 'empty select value must fall back to absolute');
});

test('negative_channel_lstar', () => {
  // Extreme reading: huge X, Z=0 -> negative linear G (and odd B) after BT.709.
  const rd = { ire: 50, X: 10.0, Y: 0.5, Z: 0 };
  for (const f of ['perceptual', 'absolute', 'hcfr']) {
    setFormula({ value: f });
    const res = S.rgbBalance(rd, WHITE_REF, 'relative', null);
    for (const ch of ['R', 'G', 'B']) {
      assert(Number.isFinite(res[ch]), f + ' ' + ch + ' must stay finite on extreme reading, got ' + res[ch]);
    }
  }
  // ynToLstar is odd-symmetric on negatives (no NaN below the a<=0 edge)
  const l = S.ynToLstar(-0.5);
  assert(Number.isFinite(l) && l < 0, 'ynToLstar(-0.5) must be finite and negative, got ' + l);
  assertClose(-l, S.ynToLstar(0.5), 1e-12, 'ynToLstar odd symmetry');
});

test('lstar_core_delegation', () => {
  // Naming structure: rgbBalanceLstar is the single core; the two L* wrappers
  // differ ONLY in the shadowWeighted flag. If either wrapper stops delegating
  // (or the gain argument flips), this fails and the deviation-ratio tests
  // above will tell you which one diverged.
  const ire = 10;
  const base = neutralWP(ire);
  const rd = { ire: ire, X: base.X * 1.02, Y: base.Y, Z: base.Z };
  const coreOff = S.rgbBalanceLstar(rd, WHITE_REF, 'relative', null, false);
  const coreOn  = S.rgbBalanceLstar(rd, WHITE_REF, 'relative', null, true);
  const abs = S.rgbBalanceAbsolute(rd, WHITE_REF, 'relative', null);
  const per = S.rgbBalancePerceptual(rd, WHITE_REF, 'relative', null);
  assert(JSON.stringify(abs) === JSON.stringify(coreOff), 'rgbBalanceAbsolute must delegate to core with shadowWeighted=false');
  assert(JSON.stringify(per) === JSON.stringify(coreOn), 'rgbBalancePerceptual must delegate to core with shadowWeighted=true');
});

test('plot_key_identity', () => {
  // The hover/plot cache key must change whenever ANY balance input changes,
  // not just the formula (the bug it exists to prevent).
  globalThis.__sel = { value: 'perceptual' };
  const k = (m, b, g) => S.meterRgbBalancePlotKey(m, b, g);
  const base = k('relative', 0.01, 7);
  assert(k('relative', 0.01, 7) === base, 'same inputs must produce the same key');
  assert(k('eotf', 0.01, 7) !== base, 'grey-ref mode must enter the key');
  assert(k('relative', 0.02, 7) !== base, 'black level must enter the key');
  assert(k('relative', 0.01, 8) !== base, 'readings generation must enter the key');
  globalThis.__sel = { value: 'absolute' };
  assert(k('relative', 0.01, 7) !== base, 'formula must enter the key');
  globalThis.__sel = { value: 'perceptual' };
  const prevGamut = S.setGamutKey('p3d65');
  assert(k('relative', 0.01, 7) !== base, 'analysis gamut must enter the key');
  S.setGamutKey(prevGamut);
  // PR-16 review: drawRGBChart may plot a caller-filtered `gs` while hover
  // re-derives from global meterReadings — same tuple, different whiteRef or
  // entry count must still not match. The key takes the whiteRef OBJECT
  // (identity assembled in exactly one place) and the identity builder is
  // the ONE assembly both plot-cache sites call.
  const w1 = { X: 0.95, Y: 1, Z: 1.089 }, w2 = { X: 0.9645, Y: 1.015, Z: 1.1054 };
  const k5 = (m, b, g, w, c) => S.meterRgbBalancePlotKey(m, b, g, w, c);
  const base5 = k5('relative', 0.01, 7, w1, 11);
  assert(k5('relative', 0.01, 7, w1, 11) === base5, 'same full inputs same key');
  assert(k5('relative', 0.01, 7, w2, 11) !== base5, 'white ref must enter the key');
  assert(k5('relative', 0.01, 7, w1, 8) !== base5, 'plot entry count must enter the key');
  assert(k5('relative', 0.01, 7, null, 11) === k5('relative', 0.01, 7, undefined, 11), 'null/undefined whiteRef agree');
  assert(S.meterRgbBalancePlotKey('relative', 0.01, 7) === k5('relative', 0.01, 7, null, null), 'legacy 3-arg call still deterministic');
  // Identity builder: distinct-IRE count (not reading count), so a
  // duplicate-IRE gs yields the same identity for the draw and hover sides.
  const gsA = [{ ire: 0 }, { ire: 50 }, { ire: 100 }, { ire: 100 }];
  const idA = S.meterRgbBalancePlotIdentity(gsA, 'relative', 0.01, w1);
  const idA2 = S.meterRgbBalancePlotIdentity([...gsA].reverse(), 'relative', 0.01, { X: 0.95, Y: 1, Z: 1.089 });
  assert(idA === idA2, 'identity stable across order and equal-but-distinct white objects');
  // The duplicate-IRE gs and the distinct-only list of the SAME IREs share
  // identity — that is what makes the draw side (balMap keyed by IRE) and
  // the hover side (iterating gs) compute the SAME key with duplicates.
  const idSameDistinct = S.meterRgbBalancePlotIdentity([{ ire: 0 }, { ire: 50 }, { ire: 100 }], 'relative', 0.01, w1);
  assert(idA === idSameDistinct, 'identity counts DISTINCT IREs — duplicate readings do not skew it');
  const idFewer = S.meterRgbBalancePlotIdentity([{ ire: 0 }, { ire: 100 }], 'relative', 0.01, w1);
  assert(idA !== idFewer, 'a genuinely smaller distinct-IRE set differs');
  assert(S.meterRgbBalancePlotIdentity(gsA, 'relative', 0.01, null) !== idA, 'null whiteRef identity differs from a real one');
});

test('noise_floor_annotation', () => {
  // Operator-selectable floor: the html select drives meterRgbBalanceNoiseFloor,
  // so the html option values must parse as the positive numbers the code
  // expects, and the webui-app.js side must NOT hard-code a constant anymore.
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  // Free-typed floor: an <input type="number">, not a <select>.
  const block = /<input[^>]*id="meterRgbBalanceNoiseFloor"[^>]*>/.exec(html);
  if (!block) throw new Error('meterRgbBalanceNoiseFloor input missing from webui-body.html');
  if (/<select[^>]*id="meterRgbBalanceNoiseFloor"/.test(html)) throw new Error('floor control regressed to a select; it must be free-typable');
  assert(/type="number"/.test(block[0]), 'floor input must be type=number');
  assert(/min="0"/.test(block[0]), 'floor input min must be 0');
  // Preset affordance: real preset buttons (NOT a datalist — iOS/Android
  // number inputs ignore datalists, and the desktop arrow was deliberately
  // removed in 07df0e2c, so a datalist preset is unreachable on touch).
  if (/id="meterRgbBalanceNoiseFloor"[^>]*\blist=/.test(html.replace(/\s+/g,' '))) throw new Error('floor input re-wired to a datalist; presets must be buttons');
  const presetBtns = [...html.matchAll(/<button[^>]*class="noise-floor-preset"[^>]*>/g)].map((m) => m[0]);
  assert(presetBtns.length >= 2, 'need >=2 preset buttons, got ' + presetBtns.length);
  assert(presetBtns.every((b) => /onclick="meterApplyNoiseFloorPreset\('[0-9.]+'\)/.test(b)), 'each preset button must apply its value via meterApplyNoiseFloorPreset');
  assert(presetBtns.every((b) => /aria-label=/.test(b)), 'preset buttons need accessible names');
  // PR-16 review: oninput must NOT persist per keystroke — type=number
  // reports '' for partial input ('0.', ''), so a mid-typing save persists
  // junk/Off and a reload during typing loses the value. Persistence lives on
  // change/blur; oninput only refreshes the availability visuals.
  assert(!/oninput="[^"]*meterSaveColorPrefs\(\)/.test(block[0]), 'oninput must not write localStorage per keystroke');
  assert(/oninput="[^"]*meterUpdateNoiseFloorControlAvailability\(\)/.test(block[0]), 'oninput must keep the live availability update');
  assert(/aria-label=/.test(block[0]), 'floor input needs an aria-label');
  const F = 0.3; // typical colorimeter repeatability; value is operator-typed
  // The source must read the select, not a fixed constant.
  if (/const METER_RGB_BALANCE_NOISE_FLOOR\s*=/.test(srcText)) throw new Error('webui-app.js still hard-codes the noise floor constant');
  // Off: WithinNoise never fires regardless of deviation size.
  globalThis.__noiseFloor = null;
  assert(S.meterRgbBalanceWithinNoise(100.0, 13.47) === false, 'Off must disable the annotation even at zero deviation');
  globalThis.__noiseFloor = { value: '', style: {} };
  assert(S.meterRgbBalanceWithinNoise(100.0, 1) === false, 'empty select value = Off');
  // Floor at F: inside/at boundary true, above false, sign-symmetric.
  globalThis.__noiseFloor = { value: String(F) };
  assert(S.meterRgbBalanceWithinNoise(100 + F / 2, 1) === true, 'inside floor');
  assert(S.meterRgbBalanceWithinNoise(100 + F, 1) === true, 'exactly at floor is within noise');
  assert(S.meterRgbBalanceWithinNoise(100 + F + 1e-9, 1) === false, 'just above floor is not');
  assert(S.meterRgbBalanceWithinNoise(100 - 2 * F, 1) === false, '-2F ungained exceeds floor (sign-symmetric)');
  // gain must be divided out: gain 3.0, plotted 0.8 pts => pre-gain 0.267.
  const expectWithin = (0.8 / 3) <= F; // pre-gain deviation vs floor
  assert(S.meterRgbBalanceWithinNoise(100.8, 3.0) === expectWithin, 'gain must be divided out (pre-gain ' + (0.8 / 3).toFixed(3) + ' vs floor ' + F + ', expected ' + expectWithin + ')');
  assert(S.meterRgbBalanceWithinNoise(NaN, 3.0) === false, 'NaN never within noise');
  // A larger typed floor widens the band: midway deviation flips to within.
  const F2 = F * 2;
  globalThis.__noiseFloor = { value: String(F2) };
  assert(S.meterRgbBalanceWithinNoise(100 + (F + F2) / 2, 1) === true, 'midway deviation within the larger floor ' + F2);
  // Garbage/negative/zero typed values resolve to Off, never a negative floor.
  for (const junk of ['abc', '-0.5', '0']) {
    globalThis.__noiseFloor = { value: junk };
    assert(S.meterRgbBalanceWithinNoise(100.0, 1) === false, 'typed "' + junk + '" must behave as Off');
  }
  // Out-of-range values are capped at the control's declared max (10), not
  // honored literally — a restored pref cannot scale the annotation envelope
  // to absurd size. Capping applies through the floor getter itself.
  globalThis.__noiseFloor = { value: '25', style: {} };
  assert(S.meterRgbBalanceNoiseFloor() === 10, 'floor above control max must cap at 10');
  assert(S.meterRgbBalanceWithinNoise(100 + 10, 1) === true, 'capped floor still annotates');
  assert(S.meterRgbBalanceWithinNoise(100 + 11, 1) === false, 'above capped floor stays bright');
  globalThis.__noiseFloor = { value: '3', style: {} };
  assert(S.meterRgbBalanceNoiseFloor() === 3, 'in-range floor passes through unchanged');
  // Sub-0.01 floors are below meter repeatability and render an invisible
  // band (and String() would print '1e-7'): resolve to Off, both in the
  // getter and in the commit-time field rewrite.
  globalThis.__noiseFloor = { value: '0.005', style: {} };
  assert(S.meterRgbBalanceNoiseFloor() === 0, 'sub-0.01 floor resolves to Off');
  S.meterCommitRgbBalanceNoiseFloorInput();
  assert(globalThis.__noiseFloor.value === '', 'sub-0.01 commit blanks the field');
  globalThis.__noiseFloor = { value: '0.05', style: {} };
  assert(S.meterRgbBalanceNoiseFloor() === 0.05, '0.05 (the step size) stays on');
  S.meterCommitRgbBalanceNoiseFloorInput();
  assert(globalThis.__noiseFloor.value === '0.05', '0.05 commits unchanged');
  globalThis.__noiseFloor = { value: '3', style: {} };
  globalThis.__noiseFloor = null;
});

test('noise_floor_applies_only_to_perceptual', () => {
  // The floor divides out the shadow gain, which only the Perceptual formula
  // applies; the affordance must report itself inactive elsewhere.
  setFormula({ value: 'absolute' });
  assert(S.meterRgbBalanceNoiseFloorApplies() === false, 'absolute: floor must report not applicable');
  setFormula({ value: 'hcfr' });
  assert(S.meterRgbBalanceNoiseFloorApplies() === false, 'hcfr: floor must report not applicable');
  setFormula({ value: 'perceptual' });
  assert(S.meterRgbBalanceNoiseFloorApplies() === true, 'perceptual: floor must report applicable');
  setFormula(null); // missing select -> 'absolute' default
  assert(S.meterRgbBalanceNoiseFloorApplies() === false, 'default formula: not applicable');
});

// The active-state tooltip is authored in webui-body.html and cached by the
// availability function on first run (single-source copy). Harness label
// stubs carry an authored title, as every real page does.
const AUTHORED_TITLE = 'Perceptual noise floor tooltip: shadow gain applies.';
function noiseLabelStub() { return { style: {}, title: AUTHORED_TITLE, dataset: {} }; }
test('noise_floor_control_availability_title_without_dimming', () => {
 // meterUpdateNoiseFloorControlAvailability swaps the title and must never
 // throw when the input does not exist yet. The row keeps the normal theme
 // look in every formula: Perceptual is not the default, so dimming it while
 // inert left the controls looking disabled for most operators. The title
 // (and the inline hint) carry the inactive state instead.
 globalThis.__noiseFloor = null;
 S.meterUpdateNoiseFloorControlAvailability(); // element missing = no-op
 globalThis.__noiseFloor = { value: '0.3', style: {} };
 globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
 setFormula({ value: 'perceptual' });
 S.meterUpdateNoiseFloorControlAvailability();
 assert(globalThis.__noiseLabel.style.opacity === '', 'perceptual: label must stay full opacity');
 assert(globalThis.__noiseFloor.style.opacity === '', 'perceptual: input must stay full opacity');
 assert(/shadow gain/.test(globalThis.__noiseLabel.title), 'perceptual: tooltip explains the annotation');
 setFormula({ value: 'absolute' });
 S.meterUpdateNoiseFloorControlAvailability();
 assert(globalThis.__noiseLabel.style.opacity === '', 'absolute: label is not dimmed');
 assert(globalThis.__noiseFloor.style.opacity === '', 'absolute: input keeps the theme look, not a disabled dim');
 assert(/Perceptual/.test(globalThis.__noiseLabel.title), 'absolute: tooltip must say how to activate');
 globalThis.__noiseFloor = null;
});

test('noise_floor_clear_button', () => {
  // The × button appears only when a floor is on, and clearing goes back to
  // Off through the same redraw path an operator edit would take.
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  const btn = /<button[^>]*id="meterRgbBalanceNoiseFloorClear"[^>]*>/.exec(html);
  if (!btn) throw new Error('clear button missing from webui-body.html');
  assert(/onclick="meterOnRgbBalanceNoiseFloorClear\(\)"/.test(btn[0]), 'clear button must invoke the clear handler');
  assert(/display:none/.test(btn[0]), 'clear button must start hidden (floor defaults to Off)');
  assert(/aria-label=/.test(btn[0]), 'clear button needs an accessible name');
  setFormula({ value: 'perceptual' });
  // The clear handler mutates the mode element IN PLACE (getElementById), so
  // the stub must be one shared mutable object — replacing __noiseMode per
  // assignment would make the handler write a discarded object. Declared at
  // the top and pinned to 'flat' so every assertion below sees a defined
  // mode regardless of what an earlier test left behind.
  const modeStub = (globalThis.__noiseMode && typeof globalThis.__noiseMode === 'object') ? globalThis.__noiseMode : { value: 'flat' };
  globalThis.__noiseMode = modeStub;
  modeStub.value = 'flat';
  // Floor on: availability update must reveal the button. The stub mirrors
  // the real button: dataset exists on every DOM element, and the updater
  // caches the authored HTML title in it — without dataset the stub would
  // skip the title branch the real DOM always takes.
  const clear = { style: {}, dataset: {}, title: 'Set the noise floor to Off' };
  globalThis.__noiseClear = clear;
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(clear.style.display === '', 'floor on: clear button must be visible');
  // Floor off (empty): button hidden again.
  globalThis.__noiseFloor = { value: '', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(clear.style.display === 'none', 'floor off: clear button must hide');
  // The handler clears the input and triggers the shared redraw exactly once.
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  const before = __noiseChangeCalls;
  S.meterOnRgbBalanceNoiseFloorClear();
  assert(globalThis.__noiseFloor.value === '', 'clear must empty the input value');
  assert(__noiseChangeCalls === before + 1, 'clear must trigger the redraw path once');
  // Missing input: no-op, no redraw, no throw.
  globalThis.__noiseFloor = null;
  const before2 = __noiseChangeCalls;
  S.meterOnRgbBalanceNoiseFloorClear();
  assert(__noiseChangeCalls === before2, 'missing input: clear must be a no-op');
  // Empirical activation sources (UX round 6): empirical mode with an EMPTY
  // field annotates from scatter alone, so (a) the × must be visible there —
  // a field-only gate hid the only one-tap Off — and (b) × must flip the mode
  // back to Flat, or clearing the field leaves the annotation on and the
  // button visibly does nothing.
  modeStub.value = 'empirical';
  globalThis.__noiseFloor = { value: '', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(clear.style.display === '', 'empirical + empty field: × must be visible (it is the only one-tap Off)');
  assert(/Flat/.test(clear.title), 'empirical: × title describes the real action (clear field + mode back to Flat)');
  modeStub.value = 'flat';
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(/Off/.test(clear.title), 'flat: × title stays the authored one');
  modeStub.value = 'empirical';
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  const before3 = __noiseChangeCalls;
  S.meterOnRgbBalanceNoiseFloorClear();
  assert(globalThis.__noiseFloor.value === '', 'empirical clear must empty the input');
  assert(modeStub.value === 'flat', 'empirical clear must switch the mode to Flat — field-only clear left the annotation on');
  assert(__noiseChangeCalls === before3 + 1, 'empirical clear must trigger the redraw path once');
  // The coverage status is a Flat-invisible element: flipping the mode via ×
  // (outside the select's own onchange) must refresh it or '· N points
  // measured' lingers under a mode that annotates nothing.
  const statusStub = { style: {}, textContent: '· 2 points measured' };
  globalThis.__modeStatus = statusStub;
  modeStub.value = 'empirical';
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  S.meterOnRgbBalanceNoiseFloorClear();
  assert(statusStub.style.display === 'none', 'clear must hide the empirical coverage status (flat mode shows nothing)');
  globalThis.__modeStatus = null;
  // Flat mode clear must NOT touch the mode select value.
  modeStub.value = 'flat';
  globalThis.__noiseFloor = { value: '0.4', style: {} };
  S.meterOnRgbBalanceNoiseFloorClear();
  assert(modeStub.value === 'flat', 'flat clear leaves mode at flat');
  modeStub.value = 'flat';
  globalThis.__noiseClear = null;
  globalThis.__noiseFloor = null;
});

test('live_deltas_carry_noise_flags', () => {
  // meterRgbDeltasForLive forwards the per-channel bal.noise flags (from
  // meterLiveRgbData) so the live bar renderer can dim noise-level bars.
  const spec = S.meterRgbDeltasForLive(null, { mode: 'balance', R: 100.1, G: 102, B: 99.9, noise: [true, false, true] });
  assert(spec.entries[0].noise === true, 'R flagged within noise must carry through');
  assert(spec.entries[1].noise === false, 'G above noise stays bright');
  assert(spec.entries[2].noise === true, 'B flagged within noise must carry through');
  // No noise array (floor off / non-perceptual): every entry bright, no crash.
  const plain = S.meterRgbDeltasForLive(null, { mode: 'balance', R: 100.1, G: 102, B: 99.9 });
  assert(plain.entries.every((e) => e.noise === false), 'missing bal.noise => all bright');
  // Delta-mode (color-series) balances never get flags attached upstream.
  const dm = S.meterRgbDeltasForLive(null, { mode: 'delta', R: 0.05, G: 0, B: -0.05 });
  assert(dm.entries.every((e) => e.noise === false), 'delta mode entries stay bright');
});

test('offscale_direction_under_view', () => {
  // The box-zoom bug this pins: comparing to plain 0/1 missed values inside
  // the axis range but outside the zoomed view window [vLo,vHi].
  const d = S.meterRgbBalanceOffScaleDir;
  assert(d(0.5, 0, 1) === 0, 'inside full axis is inside');
  assert(d(-0.1, 0, 1) === -1, 'below axis is -1');
  assert(d(1.2, 0, 1) === 1, 'above axis is +1');
  // Zoomed view covering only [0.4,0.6]: 0.2 is inside the AXIS but below the
  // VIEW — the case the pre-fix comparison scored as 0 (inside) and never
  // flagged, so no marker appeared under a vertical box-zoom.
  assert(d(0.2, 0.4, 0.6) === -1, 'inside axis but below zoomed view must flag -1');
  assert(d(0.9, 0.4, 0.6) === 1, 'inside axis but above zoomed view must flag +1');
  assert(d(0.5, 0.4, 0.6) === 0, 'inside the zoomed view is inside');
  assert(d(NaN, 0, 1) === 0, 'NaN never flagged');
  // Missing window bounds fall back to the full [0,1] axis.
  assert(d(1.5, undefined, undefined) === 1, 'missing bounds default to full axis');
});

test('noise_floor_input_commits_to_applied_value', () => {
  // The effective floor caps at 10 and resolves garbage to Off; the field must
  // never display a number that differs from the applied annotation.
  const commit = S.meterCommitRgbBalanceNoiseFloorInput;
  setFormula({ value: 'perceptual' });
  const cases = [
    ['20', '10', 'over-cap rewrites to the cap'],
    ['0.500', '0.5', 'trailing zeros normalize'],
    ['  0.3 ', '0.3', 'surrounding spaces trim'],
    ['-1', '', 'negative resolves to Off'],
    ['abc', '', 'non-numeric resolves to Off'],
    ['0', '', 'zero resolves to Off'],
    ['0.2', '0.2', 'valid value untouched'],
    ['10', '10', 'cap boundary untouched'],
    ['', '', 'empty stays empty'],
  ];
  for (const [input, expected, what] of cases) {
    globalThis.__noiseFloor = { value: input };
    commit();
    assert(globalThis.__noiseFloor.value === expected,
      what + ': got ' + JSON.stringify(globalThis.__noiseFloor.value) + ', expected ' + JSON.stringify(expected));
    // The committed field value must agree with what the annotation reads.
    const applied = S.meterRgbBalanceNoiseFloor();
    if (expected === '') assert(applied === 0, what + ': annotation must be Off when field is Off');
    else assertClose(applied, Number(expected), 1e-9, what + ': annotation matches field');
  }
  // Missing input: no-op, no throw.
  globalThis.__noiseFloor = null;
  commit();
});

test('noise_floor_change_handler_commits_before_redraw', () => {
  // The change handler normalizes the field before triggering the shared
  // redraw, so a preset pick or Enter can never redraw with a stale value.
  globalThis.__noiseFloor = { value: '25', style: {}, closest: () => globalThis.__noiseLabel };
  globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
  const before = __noiseChangeCalls;
  S.meterOnRgbBalanceNoiseFloorChange();
  assert(globalThis.__noiseFloor.value === '10', 'change handler rewrites over-cap before redraw');
  assert(__noiseChangeCalls === before + 1, 'change handler still triggers the shared redraw once');
  globalThis.__noiseFloor = null;
});

test('noise_floor_blur_commit_is_wired_in_html', () => {
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  const input = /<input[^>]*id="meterRgbBalanceNoiseFloor"[^>]*>/.exec(html);
  if (!input) throw new Error('noise floor input missing from webui-body.html');
  assert(/onblur="meterCommitRgbBalanceNoiseFloorInput\(\)/.test(input[0]), 'blur must commit the field');
  assert(/meterSaveColorPrefs\(\)/.test(/onblur="([^"]*)"/.exec(input[0])[1]), 'blur must re-persist after commit');
});

test('noise_floor_inactive_hint_offers_one_tap_perceptual_switch', () => {
  // Floor set while formula is Absolute: an inline hint must appear (touch
  // screens never hover the dimmed label). Perceptual or floor Off: hidden.
  const hint = { style: {} };
  globalThis.__noiseHint = hint;
  globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  setFormula({ value: 'absolute' });
  S.meterUpdateNoiseFloorControlAvailability();
  assert(hint.style.display === '', 'floor on + absolute: hint visible');
  setFormula({ value: 'perceptual' });
  S.meterUpdateNoiseFloorControlAvailability();
  assert(hint.style.display === 'none', 'perceptual: hint hidden');
  setFormula({ value: 'absolute' });
  globalThis.__noiseFloor = { value: '', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(hint.style.display === 'none', 'floor off: hint hidden');
  // One-tap switch: selects Perceptual on the picker, keeps the floor value,
  // and runs the shared formula-change redraw path exactly once.
  const sel = { value: 'absolute' };
  globalThis.__sel = sel;
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  const before = __noiseChangeCalls;
  S.meterSwitchToPerceptualRgbBalance();
  assert(sel.value === 'perceptual', 'switch sets the formula picker');
  assert(globalThis.__noiseFloor.value === '0.5', 'switch keeps the floor value');
  assert(__noiseChangeCalls === before + 1, 'switch triggers the shared redraw once');
  assert(S.meterRgbBalanceNoiseFloorApplies() === true, 'after switch the floor applies');
  // Missing picker: still runs the redraw path, no throw.
  globalThis.__sel = null;
  S.meterSwitchToPerceptualRgbBalance();
  assert(__noiseChangeCalls === before + 2, 'missing picker: redraw still fires');
  // Empirical mode with an EMPTY typed field is a legitimate activation of
  // annotation (Active() covers it) — under a non-Perceptual formula it must
  // show the same one-tap repair hint. The old field-only gate hid it.
  globalThis.__noiseFloor = { value: '', style: {} };
  globalThis.__noiseMode = { value: 'empirical' };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(hint.style.display === '', 'empirical + empty field + absolute: hint visible');
  globalThis.__noiseMode = null;
  globalThis.__noiseHint = null;
});

test('series_poll_feeds_and_keeps_noise_scatter', () => {
  // Bench-reported defect: 'run the series twice' built no scatter — the
  // poller's meterReplaceReadings wiped the store every cycle and nothing
  // on the series path ever called the recorder. Pin both halves in the
  // workspace source: the poll keeps history AND records each incoming
  // reading; a revert of either half fails this test.
  const ws = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-workspace.js'), 'utf8');
  const pollStart = ws.indexOf('async function meterPollSeries');
  if (pollStart < 0) throw new Error('meterPollSeries not found');
  const poll = ws.slice(pollStart, ws.indexOf('async function', pollStart + 10));
  const pollFlat = poll.replace(/\s+/g, ' ');
  assert(pollFlat.includes('meterReplaceReadings(incoming, true)')
    || pollFlat.includes('meterReplaceReadings(incoming,true)'),
    'poll replaceReadings must pass keepNoiseHistory=true');
  assert(/meterRecordReadingNoise\(rd *, *rd\)/.test(pollFlat),
    'poll records each incoming reading into the scatter store');
  // Review #22 finding 1 — the sibling replace sites: inside the poll loop
  // EVERY meterReplaceReadings is an in-run array swap (selection white
  // re-seat each cycle, completion re-seat), so EVERY call in the function
  // must pass keepNoiseHistory=true. A bare call anywhere in here is a wipe
  // that deletes what the record loop just stored — selection greyscale runs
  // then accumulate zero scatter while the row says 're-run the series'.
  const replaceCalls = pollFlat.match(/meterReplaceReadings\(/g) || [];
  const keepCalls = pollFlat.match(/meterReplaceReadings\([^;]*,\s*true\)/g) || [];
  assert(replaceCalls.length > 0 && keepCalls.length === replaceCalls.length,
    'every meterReplaceReadings inside meterPollSeries keeps noise history (found '
    + keepCalls.length + '/' + replaceCalls.length + ' with keepNoiseHistory=true)');
});

test('run_start_keeps_noise_scatter', () => {
  // Bench follow-up: with the poll path fixed, 'run the series twice' STILL
  // pinned at 'pass 1 done — re-run'. meterRunSeries' full-run branch wiped
  // readings (and with them the scatter store) at run start — deleting pass 1
  // the instant pass 2 began, so the store could never exceed 1 sample/step.
  // A re-run is the same measurement context; the affordance lives or dies
  // here. Pin every meterReplaceReadings inside meterRunSeries keeps history.
  const ws = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-workspace.js'), 'utf8');
  const runStart = ws.indexOf('async function meterRunSeries');
  if (runStart < 0) throw new Error('meterRunSeries not found');
  const runBody = ws.slice(runStart, ws.indexOf('async function meterPollSeries', runStart));
  const runFlat = runBody.replace(/\s+/g, ' ');
  const calls = runFlat.match(/meterReplaceReadings\(/g) || [];
  const keeps = runFlat.match(/meterReplaceReadings\([^;]*,\s*true\)/g) || [];
  assert(calls.length > 0 && keeps.length === calls.length,
    'every meterReplaceReadings inside meterRunSeries keeps noise history (found '
    + keeps.length + '/' + calls.length + ' with keepNoiseHistory=true)');
});

test('noise_floor_mode_status_refreshed_on_prefs_restore', () => {
  // Reload into Empirical mode: the session scatter store starts EMPTY, so
  // the load path must refresh the coverage status or the row lies until the
  // first new reading. Structural pin: the updater call must come after the
  // mode setVal inside meterLoadColorPrefs.
  const i = srcText.indexOf('function meterLoadColorPrefs');
  if (i < 0) throw new Error('meterLoadColorPrefs not found');
  const body = srcText.slice(i, srcText.indexOf('function ', srcText.indexOf("setVal('meterNoiseFloorMode'", i)));
  const setMode = body.indexOf("setVal('meterNoiseFloorMode'");
  const refresh = body.indexOf('meterUpdateNoiseFloorModeStatus()');
  assert(setMode >= 0, 'load restores the mode select');
  assert(refresh > setMode, 'load refreshes the mode-status row after restoring the mode');
});

test('noise_floor_inactive_hint_is_wired_in_html', () => {
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  const btn = /<button[^>]*id="meterRgbBalanceNoiseFloorHint"[^>]*>/.exec(html);
  if (!btn) throw new Error('inactive-hint button missing from webui-body.html');
  assert(/onclick="meterSwitchToPerceptualRgbBalance\(\)"/.test(btn[0]), 'hint must invoke the switch handler');
  assert(/display:none/.test(btn[0]), 'hint must start hidden');
  assert(/aria-label=/.test(btn[0]), 'hint needs an accessible name');
  // Theme token, not a hard-coded hex: the light theme's --orange (#a55300)
  // stays legible on white; a fixed amber would wash out.
  assert(/color:var\(--orange/.test(btn[0]), 'hint color must use the themed --orange token');
});

test('preset_button_applies_through_commit_path', () => {
  // A preset tap writes the field and runs the shared change path (which
  // commit-normalizes first), so the field can never disagree with the
  // annotation the tap draws.
  globalThis.__noiseFloor = { value: '', style: {} };
  const before = __noiseChangeCalls;
  S.meterApplyNoiseFloorPreset('0.5');
  assert(globalThis.__noiseFloor.value === '0.5', 'preset writes the field');
  assert(__noiseChangeCalls === before + 1, 'preset triggers the redraw path once');
  assertClose(S.meterRgbBalanceNoiseFloor(), 0.5, 1e-9, 'annotation reads the preset value');
  // Missing input: no-op, no throw, no redraw.
  globalThis.__noiseFloor = null;
  S.meterApplyNoiseFloorPreset('0.5');
  assert(__noiseChangeCalls === before + 1, 'missing input: preset tap is a no-op');
});

test('tapping_active_preset_turns_floor_off', () => {
  // aria-pressed advertises a toggle; the control must release too. Tapping
  // the active preset clears the field through the same commit path.
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  const before = __noiseChangeCalls;
  S.meterApplyNoiseFloorPreset('0.5');
  assert(globalThis.__noiseFloor.value === '', 'active preset tap turns Off');
  assert(__noiseChangeCalls === before + 1, 'Off tap redraws once');
  assert(S.meterRgbBalanceNoiseFloor() === 0, 'annotation Off after toggle');
  // A different preset still switches (not a toggle-off).
  S.meterApplyNoiseFloorPreset('1');
  assert(globalThis.__noiseFloor.value === '1', 'other preset applies from an active preset');
  // Numeric equality: typed '1.0' vs preset '1' toggles Off too.
  globalThis.__noiseFloor = { value: '1.0', style: {} };
  S.meterApplyNoiseFloorPreset('1');
  assert(globalThis.__noiseFloor.value === '', '1.0 == 1 toggles Off');
  // Tapping while Off re-applies (not stuck).
  S.meterApplyNoiseFloorPreset('1');
  assert(globalThis.__noiseFloor.value === '1', 'tap from Off re-applies');
});

function fakePresetBtn(value) {
  return { dataset: { value }, style: {}, _pressed: null, setAttribute(k, v) { if (k === 'aria-pressed') this._pressed = v; } };
}

test('active_preset_is_highlighted_and_aria_pressed', () => {
  globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  const b2 = fakePresetBtn('0.2'), b5 = fakePresetBtn('0.5'), b1 = fakePresetBtn('1');
  globalThis.__presetBtns = [b2, b5, b1];
  setFormula({ value: 'perceptual' });
  // Floor equals a preset: exactly that button lights; the others reset.
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(b5.style.borderColor === 'var(--accent,#5b7fff)', 'matching preset gets accent border');
  assert(b5._pressed === 'true', 'matching preset aria-pressed=true');
  assert(b2.style.borderColor === '' && b2._pressed === 'false', 'non-matching preset stays neutral');
  // Typed value matching no preset: nothing highlighted (also information).
  globalThis.__noiseFloor = { value: '0.35', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert([b2, b5, b1].every((b) => b.style.borderColor === '' && b._pressed === 'false'), 'unmatched typed value highlights none');
  // Floor Off: everything resets, including a previously lit button.
  globalThis.__noiseFloor = { value: '', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  assert(b5.style.borderColor === '' && b5._pressed === 'false', 'Off resets the lit preset');
  // No preset row in the DOM (early call): must not throw.
  globalThis.__presetBtns = [];
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  S.meterUpdateNoiseFloorControlAvailability();
  globalThis.__presetBtns = null;
  S.meterUpdateNoiseFloorControlAvailability();
  globalThis.__noiseFloor = null;
});

test('inactive_formula_keeps_row_styled_and_shows_the_hint', () => {
  // An inactive floor (non-Perceptual formula) is explained by the amber
  // hint, not by greying the controls: the input, presets and label keep
  // the theme look, and the hint is visible at full opacity.
  const hint = { style: {} };
  globalThis.__noiseHint = hint;
  const b2 = fakePresetBtn('0.2');
  globalThis.__presetBtns = [b2];
  globalThis.__noiseLabel = { style: {}, title: 'Perceptual noise floor tooltip: shadow gain applies.', dataset: {} };
  globalThis.__noiseFloor = { value: '0.5', style: {} };
  setFormula({ value: 'absolute' });
  S.meterUpdateNoiseFloorControlAvailability();
  assert(globalThis.__noiseFloor.style.opacity === '', 'inactive: input is not dimmed');
  assert(b2.style.opacity === '', 'inactive: presets are not dimmed');
  assert(globalThis.__noiseLabel.style.opacity === '', 'inactive: container label stays bright');
  assert(hint.style.opacity === undefined, 'inactive: hint carries no dim of its own');
  assert(hint.style.display === '', 'inactive: hint visible');
  // Perceptual: still undimmed, and the hint goes away.
  setFormula({ value: 'perceptual' });
  S.meterUpdateNoiseFloorControlAvailability();
  assert(globalThis.__noiseFloor.style.opacity === '' && b2.style.opacity === '', 'active: input and presets undimmed');
  assert(hint.style.display === 'none', 'active: hint hidden');
  globalThis.__noiseHint = null;
  globalThis.__presetBtns = null;
  globalThis.__noiseFloor = null;
});

test('noise_floor_row_has_coarse_pointer_touch_target_css', () => {
  // F-04: every target in the row is compact; a coarse-pointer media block
  // must raise the input, presets, clear ×, and hint to 44px. If this fails,
  // the row regressed to sub-44px touch targets on bench screens.
  const css = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-theme.css'), 'utf8');
  const m = /@media\(pointer:coarse\)\{([\s\S]*?)\}\s*\n#meterSettingsGrid/.exec(css);
  if (!m) throw new Error('coarse-pointer block for the noise-floor row missing from webui-theme.css');
  const block = m[1];
  assert(/min-height:44px/.test(block), '44px min-height rule present');
  for (const sel of ['.noise-floor-preset', '#meterRgbBalanceNoiseFloorClear', '#meterRgbBalanceNoiseFloorHint', '#meterRgbBalanceNoiseFloor\\b'.replace('\\b','')]) {
    assert(block.includes(sel.replace(/\\b/,'')), 'block covers ' + sel);
  }
  // The Empirical-mode select joined the row after the first touch pass
  // and measured 94x28 under pointer:coarse: the one control that turns the
  // whole empirical feature on was the smallest target in the row. The loop
  // above cannot catch it — a bare substring match on the input id also hits
  // the select id (prefix) — so pin its own declaration, anchored.
  assert(/#meterNoiseFloorControl #meterNoiseFloorMode\{min-height:44px\}/.test(block),
    'mode select has its own 44px min-height rule');
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  assert(/id="meterNoiseFloorControl"/.test(html), 'row label carries the scoping id');
});

test('preset_html_data_value_matches_onclick', () => {
  // The highlight compares data-value to the applied floor; if the two
  // attributes on a button ever disagree, the row lies about which is active.
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  const btns = [...html.matchAll(/<button[^>]*class="noise-floor-preset"[^>]*>/g)].map((m) => m[0]);
  assert(btns.length >= 2, 'preset buttons present');
  for (const b of btns) {
    const dv = /data-value="([0-9.]+)"/.exec(b);
    const oc = /meterApplyNoiseFloorPreset\('([0-9.]+)'\)/.exec(b);
    if (!dv || !oc) throw new Error('preset button missing data-value or onclick value');
    assert(Number(dv[1]) === Number(oc[1]), 'data-value must equal the onclick value, got ' + dv[1] + ' vs ' + oc[1]);
  }
});

// ---------------------------------------------------------------------------
// Workspace companion: meterGreyTvColumnHtml lives in webui-workspace.js and
// renders the HTML live-RGB columns. Same brace-extraction trick, own sandbox.
// It consumes the meterRgbDeltasForLive entry shape, so the noise flag flowing
// from that spec into the dimmed fill + hover title is pinned end-to-end here.
// ---------------------------------------------------------------------------
const WS_PATH = path.join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-workspace.js');
const wsText = fs.readFileSync(WS_PATH, 'utf8');

function extractFrom(text, name) {
  const re = new RegExp('^function\\s+' + name + '\\s*\\(', 'm');
  const m = text.match(re);
  if (!m) throw new Error('anchor not found for function ' + name);
  const second = new RegExp('^function\\s+' + name + '\\s*\\(', 'gm');
  let count = 0;
  while (second.exec(text) !== null) count++;
  if (count !== 1) throw new Error('ambiguous anchors for function ' + name + ' (' + count + ')');
  // reuse the state machine in extractFunction by slicing from the anchor to a
  // sentinel: wrap so the brace matcher only sees this function's text.
  return extractFunction(text.slice(m.index), name);
}

const WS_STUBS = String.raw`
// Collaborators of meterGreyTvColumnHtml — the column formatter and step value
// are not under test; pin only the noise-flag handling in the fill markup.
function meterGreyTvFormatInputValue(v) { return String(v == null ? '' : v); }
function meterGreyTvFormatLiveValue(entry) { return entry && entry.labelV != null ? Number(entry.labelV).toFixed(2) + '%' : '--'; }
function meterGreyTvChannelStep() { return 1; }
function meterRgbBalanceNoiseFloor() { return globalThis.__wsNoiseFloor || 0; }
// mirror of the webui-app.js formatter (extracted separately; the column
// renderer only ever sees already-resolved per-entry floor numbers)
function meterFormatNoiseFloorValue(v) {
  const n = Number(v);
  if (!Number.isFinite(n) || n <= 0) return 'Off';
  return (Math.abs(n - Math.round(n)) < 1e-9) ? String(Math.round(n)) : String(Math.round(n * 100) / 100);
}
`;
const wsColumnHtml = new Function(
  WS_STUBS + '\n' + extractFrom(wsText, 'meterGreyTvColumnHtml') + '\n return meterGreyTvColumnHtml;'
)();

function wsColumn(entry, readOnly) {
  return wsColumnHtml('R', 'R', '#f44', 50, entry, 5, false, !!readOnly);
}

test('html_live_column_noise_fill_dims_and_explains', () => {
  // The title now names the entry's EFFECTIVE floor (liveEntry.floor), not a
  // re-read of the flat field — empirical floors vary per point.
  const noise = wsColumn({ v: 0.1, labelV: 100.1, showPlus: true, noise: true, floor: 0.5 });
  assert(noise.includes('opacity:.45'), 'within-noise fill dims');
  assert(noise.includes('title="Deviation is within the meter noise floor'), 'dimmed fill carries hover explanation');
  assert(noise.includes('±0.5 L* pre-gain'), 'explanation names the entry floor value');
  const empirical = wsColumn({ v: 0.31, labelV: 100.31, showPlus: true, noise: true, floor: 0.8451 });
  assert(empirical.includes('±0.85 L* pre-gain'), 'irrational empirical floor prints at 2dp');
  const bright = wsColumn({ v: 2, labelV: 102, showPlus: true, noise: false });
  assert(!bright.includes('opacity:.45'), 'bright fill untouched');
  assert(!bright.includes('noise floor'), 'bright fill has no noise title');
  const nullEntry = wsColumn(null);
  assert(nullEntry.includes('display:none'), 'null entry stays hidden');
});

test('html_live_column_readonly_variant_also_carries_noise_title', () => {
  const ro = wsColumn({ v: 0.05, labelV: 100.05, showPlus: true, noise: true, floor: 0.3 }, true);
  assert(ro.includes('is-readonly'), 'readonly variant rendered');
  assert(ro.includes('opacity:.45'), 'readonly within-noise fill dims');
  assert(ro.includes('noise floor'), 'readonly dimmed fill carries hover explanation');
});

test('canvas_delta_bar_titles_come_from_noise_flags', () => {
  // The canvas renderer cannot show per-bar tooltips, so it summarizes flagged
  // channels on the canvas element title. Extract the title block by anchor:
  // a regression that drops it silently returns the dimmed bars to cryptic.
  const appSrc = srcText;
  const idx = appSrc.indexOf('function drawDeltaBarsVertical(');
  assert(idx >= 0, 'drawDeltaBarsVertical anchor present');
  const body = appSrc.slice(idx, idx + 2000);
  assert(body.includes('c.title='), 'canvas title set from spec');
  assert(body.includes('e.noise'), 'title built from per-entry noise flags');
  assert(body.includes('noise floor'), 'title text explains the noise floor');
});

// ---------------------------------------------------------------------------
// Source-anchor regressions (PR-16 review round): the behaviors below live in
// functions too DOM-heavy for this extraction harness, so pin their key
// invariants textually. A refactor of the matched block trips these — update
// the anchor deliberately, the invariant is the point.
// ---------------------------------------------------------------------------
test('prefs_re_save_happens_after_full_restore', () => {
  // meterLoadColorPrefs must NOT call meterSaveColorPrefs mid-restore: the
  // save serializes the whole DOM, and un-restored controls would overwrite
  // the operator's stored prefs with HTML defaults (silent loss on 2nd
  // reload — PR-16 review CRITICAL). The re-save must sit after the LAST
  // setVal/setChk. Comment lines mentioning the call do not count.
  const fn = extractFunction(srcText, 'meterLoadColorPrefs');
  const lines = fn.split('\n').filter((l) => !/^\s*\/\//.test(l));
  const saveLines = lines
    .map((l, i) => [l.includes('meterSaveColorPrefs'), i])
    .filter(([has]) => has)
    .map(([, i]) => i);
  if (saveLines.length === 0) throw new Error('load path must re-save the committed noise floor (after the full restore)');
  let lastRestore = -1;
  lines.forEach((l, i) => { if (/\bset(Val|Chk)\(/.test(l)) lastRestore = i; });
  assert(saveLines.every((i) => i > lastRestore),
    'every meterSaveColorPrefs call must follow the last setVal/setChk (mid-load save clobbers un-restored prefs)');
});

test('hover_noise_annotation_skips_noChroma_points', () => {
  // A noChroma patch (zero light) carries the 100/100/100 sentinel; annotating
  // it 'within meter noise' asserts noise for a point that emitted none.
  const idx = wsText.indexOf('function chartHandleHover(');
  assert(idx >= 0, 'chartHandleHover anchor present');
  const body = wsText.slice(idx, idx + 4000);
  const gate = /if\(meterRgbBalanceNoiseFloorAnnotationLive\(\)&&!bal\.noChroma\)/.exec(body);
  if (!gate) throw new Error('hover noise annotation must be gated on !bal.noChroma');
  // The hit-zone fallback for a missing white ref must also mark noChroma,
  // otherwise a white-less chart still annotates.
  const reg = wsText.slice(wsText.indexOf('function chartRegisterInteraction('));
  assert(/:\{R:100,G:100,B:100,noChroma:true\}/.test(reg.slice(0, 4000)),
    'chartRegisterInteraction white-less fallback must carry noChroma:true');
});

test('noise_band_gain_comes_from_reading', () => {
  // The band half-width must use the same gain object the plotted values and
  // the tooltip divide by: the reading (analysis stamps live there), with the
  // step only as fallback.
  const idx = wsText.indexOf('function drawRGBChart(');
  assert(idx >= 0, 'drawRGBChart anchor present');
  const body = wsText.slice(idx, wsText.indexOf('function ', idx + 10));
  assert(/const rdZone=readingMap&&readingMap\[step\.ire\];/.test(body)&&/meterPerceptualRgbBalanceGain\(rdZone\)/.test(body),
    'noise band gain must resolve through readingMap[step.ire] into rdZone');
  assert(/if\(!rdZone\) return;/.test(body),
    'band must SKIP a step with no reading — the step fallback reintroduced the skew the comment forbids');
});

test('empirical_floor_from_repeat_scatter', () => {
  // Empirical mode (round 7 raw-sample architecture): the store holds RAW
  // readings; sigma re-derives each sample's pre-gain deviation through the
  // real rgbBalancePerceptual against the CURRENT common reference, then
  // takes the dominant-channel sample stdev. Expected values come from the
  // independent preGainDev/expectedSigmaOf fixtures above — not from
  // re-running the source's own path.
  globalThis.__noiseMode = null;
  globalThis.__noiseFloor = { value: '0.3' };
  assert(S.meterRgbBalanceNoiseFloorMode() === 'flat', 'missing select defaults to flat');
  globalThis.__noiseMode = { value: 'empirical' };
  assert(S.meterRgbBalanceNoiseFloorMode() === 'empirical', 'select drives the mode');
  globalThis.__greyRef = 'relative';
  globalThis.__whiteRef = neutralRaw(100);
  globalThis.__blackY = 0;
  S.meterReplaceReadings([]); // wipe store
  const step = { name: '45%' };
  // Flat mode ignores history entirely.
  assert(S.meterEmpiricalNoiseFloorFor(step) === null, 'flat mode: no empirical floor');
  globalThis.__noiseMode = { value: 'empirical' };
  // Empirical mode, no history: null -> effective floor falls back to flat.
  assert(S.meterEmpiricalNoiseFloorFor(step) === null, 'no history yet: null');
  assertClose(S.meterRgbBalanceEffectiveNoiseFloor(step), 0.3, 1e-9, 'fallback = flat field');
  // ire:10 fixtures exercise the shadow gain end to end: the re-derivation
  // multiplies by gain and divides it back out, so sigma is gain-free. A
  // missing division would inflate every value ~13x and break the
  // assertClose below (that IS the pre-gain pin in the new architecture).
  const r1 = Object.assign(neutralRaw(45), { ire: 10 });
  const r2 = Object.assign({ X: FIX_WP.X * 45 + 0.02, Y: 45, Z: FIX_WP.Z * 45 }, { ire: 10 });
  const r3 = Object.assign({ X: FIX_WP.X * 45, Y: 45, Z: FIX_WP.Z * 45 + 0.02 }, { ire: 10 });
  S.meterRecordReadingNoise(r1, step);
  assert(S.meterEmpiricalNoiseFloorFor(step) === null, 'one sample: still no sigma');
  S.meterRecordReadingNoise(r2, step);
  assertClose(S.meterStepNoiseSigma(S.meterStepNoiseKey(step)), expectedSigmaOf([r1, r2]), 1e-9,
    'two-sample sigma = dominant-channel stdev of re-derived pre-gain deviations');
  S.meterRecordReadingNoise(r3, step);
  const expSigma = expectedSigmaOf([r1, r2, r3]);
  const f = S.meterEmpiricalNoiseFloorFor(step);
  assertClose(f, METER_NOISE_HISTORY_K * expSigma, 1e-9, 'floor = k\u00b7sigma of the re-derived scatter');
  // The flag now judges against k\u00b7sigma, not the flat 0.3.
  assert(S.meterRgbBalanceWithinNoise(100 + f * 1.25, 1, step) === false, 'empirical floor replaces the flat verdict');
  assert(S.meterRgbBalanceWithinNoise(100 + f * 0.75, 1, step) === true, 'inside k\u00b7sigma flags');
  // An unknown step (no history) still uses the flat floor.
  assert(S.meterRgbBalanceWithinNoise(100.25, 1, { name: '5%' }) === true, 'unknown step: flat fallback');
  // Re-delivering the SAME (last) XYZ is ONE measurement, not scatter
  // evidence — the dedupe is consecutive-only by design: a stale series poll
  // re-delivers the newest reading, and a genuinely re-aimed meter never
  // reproduces an identical X/Y/Z triple.
  const sigmaBefore = S.meterStepNoiseSigma(S.meterStepNoiseKey(step));
  S.meterRecordReadingNoise(r3, step);
  assertClose(S.meterStepNoiseSigma(S.meterStepNoiseKey(step)), sigmaBefore, 1e-12,
    'duplicate XYZ poll must not add a sample');
  // BUT identical XYZ with a NEW timestamp is a genuine repeat measurement
  // (bench: settled panel + i1 returns bit-identical readings for a whole
  // second series run; timestamp-blind dedupe pinned 'pass 1 done' forever).
  const valsBefore = S.meterNoiseHistoryStore().get(S.meterStepNoiseKey(step)).vals.length;
  S.meterRecordReadingNoise(Object.assign({}, r3, { timestamp: 999 }), step);
  assert(S.meterNoiseHistoryStore().get(S.meterStepNoiseKey(step)).vals.length === valsBefore + 1,
    'identical XYZ with new timestamp records a second sample');
  // Repeats re-derived as bit-identical raws give sigma 0: floor falls back
  // to typed (design kept) and the note says the meter cannot resolve noise
  // here, not 'measured scatter'.
  const stepZero = { name: 'zero\u03c3%' };
  const zeroRaw = Object.assign(neutralRaw(50), { timestamp: 1 });
  S.meterRecordReadingNoise(zeroRaw, stepZero);
  S.meterRecordReadingNoise(Object.assign({}, zeroRaw, { timestamp: 2 }), stepZero);
  assert(S.meterEmpiricalNoiseFloorFor(stepZero) === null,
    '\u03c3==0 (all-identical repeats) falls back to typed floor');
  assert(S.meterNoiseFloorSourceNote(stepZero).includes('identical readings'),
    '\u03c3==0 note names quantization, not measured scatter');
  // Sub-resolution scatter (review #22 finding 1): two NEAR-identical raw
  // samples give a tiny positive \u03c3; k\u00b7\u03c3 below the flat control's
  // 0.01 L* resolution bound is quantization — typed fallback, and the note
  // must say so.
  const stepTiny = { name: 'tiny\u03c3%' };
  const t1 = Object.assign(neutralRaw(60), { timestamp: 1 });
  const t2 = Object.assign({ X: FIX_WP.X * 60 + 0.003, Y: 60, Z: FIX_WP.Z * 60 }, { timestamp: 2 });
  S.meterRecordReadingNoise(t1, stepTiny);
  S.meterRecordReadingNoise(t2, stepTiny);
  const tinySig = S.meterStepNoiseSigma(S.meterStepNoiseKey(stepTiny));
  assert(tinySig > 0 && METER_NOISE_HISTORY_K * tinySig < METER_NOISE_FLOOR_MIN,
    'sub-minimum \u03c3 fixture (positive \u03c3, k\u00b7\u03c3 < 0.01)');
  assert(S.meterEmpiricalNoiseFloorFor(stepTiny) === null,
    'k\u00b7\u03c3 below the 0.01 bound falls back to typed floor');
  assertClose(S.meterRgbBalanceEffectiveNoiseFloor(stepTiny), 0.3, 1e-9,
    'effective floor for sub-minimum-\u03c3 point is the typed flat value');
  assert(S.meterNoiseFloorSourceNote(stepTiny).includes('cannot resolve its noise'),
    'sub-minimum-\u03c3 note discloses the typed-floor fallback');
  // A \u03c3 whose k\u00b7\u03c3 is AT/above the bound still earns its own floor.
  const stepEdge = { name: 'edge\u03c3%' };
  const e1 = Object.assign(neutralRaw(70), { timestamp: 1 });
  const e2 = Object.assign({ X: FIX_WP.X * 70 + 0.01, Y: 70, Z: FIX_WP.Z * 70 }, { timestamp: 2 });
  S.meterRecordReadingNoise(e1, stepEdge);
  S.meterRecordReadingNoise(e2, stepEdge);
  assertClose(S.meterEmpiricalNoiseFloorFor(stepEdge), METER_NOISE_HISTORY_K * expectedSigmaOf([e1, e2]), 1e-9,
    '\u03c3 just above the bound still produces its empirical floor');
  // Gates: non-greyscale and non-real readings record nothing.
  globalThis.__recIsGrey = false;
  S.meterRecordReadingNoise({ X: 2, Y: 2, Z: 2 }, { name: 'red-patch' });
  assert(S.meterEmpiricalNoiseFloorFor({ name: 'red-patch' }) === null, 'color patch records nothing');
  globalThis.__recIsGrey = true;
  globalThis.__recIsReal = false;
  S.meterRecordReadingNoise({ X: 3, Y: 3, Z: 3 }, { name: 'shell-step' });
  assert(S.meterEmpiricalNoiseFloorFor({ name: 'shell-step' }) === null, 'unread shell records nothing');
  globalThis.__recIsReal = true;
  // Readings without usable luminance record nothing (raw store gate).
  S.meterRecordReadingNoise({ X: 0, Y: 0, Z: 0 }, { name: 'dark-step' });
  assert(S.meterNoiseHistoryStore().get('dark-step') === undefined, 'Y<=0 reading records nothing');
  // Store reset path: meterReplaceReadings clears it on series switch.
  // Raw-sample seed: neutral at Y=100 plus a chromaticity jitter (dx in X).
  const seed = (jitters) => jitters.map(j => ({ X: FIX_WP.X * 100 + j, Y: 100, Z: FIX_WP.Z * 100 }));
  globalThis.__whiteRef = neutralRaw(100);
  const store = S.meterNoiseHistoryStore();
  store.set('45%', { vals: seed([0, 0.05]) });
  assert(S.meterStepNoiseSigma('45%') > 0, 'store is shared module state');
  // Default replace = series switch: history wiped.
  S.meterReplaceReadings([{ name: '5%', Y: 1 }]);
  assert(S.meterStepNoiseSigma('45%') === null, 'default replaceReadings wipes history');
  // keepNoiseHistory=true = in-run poll replace: history SURVIVES, which is
  // what makes 'run the series twice' accumulate (bench-reported defect:
  // the poll wiped every cycle, so two runs left the count at zero).
  // NB: the default wipe above replaced the Map itself — refetch before use.
  const store2 = S.meterNoiseHistoryStore();
  store2.set('45%', { vals: seed([0, 0.05]) });
  S.meterReplaceReadings([{ name: '5%', Y: 1 }], true);
  assert(S.meterStepNoiseSigma('45%') > 0, 'poll replaceReadings keeps history');
  // Floor-source annotation: the same ±number must say whether it came
  // from measured scatter or the typed fallback (UX: same-number ambiguity).
  globalThis.__noiseMode = { value: 'empirical' };
  S.meterNoiseHistoryStore().set('note%', { vals: seed([0, 0.05, 0.1, -0.05]) });
  assert(S.meterNoiseFloorSourceNote({ name: 'note%' }) === ' · measured scatter (4 readings)',
    'measured point names its sample count');
  assert(S.meterNoiseFloorSourceNote({ name: 'nope%' }) ===
    ' · no history at this point yet — using typed floor; re-read this patch to measure it',
    'fallback point says typed + names the repair');
  // 1 sample is not 'no history': the patch WAS read; ask for exactly one
  // more (bench: after a first series pass every point sat at 1 sample and
  // the UI told the operator to start over).
  S.meterNoiseHistoryStore().set('one%', { vals: seed([0]) });
  assert(S.meterNoiseFloorSourceNote({ name: 'one%' }).includes('1 reading so far'),
    '1-sample point asks for one more, not a restart');
  globalThis.__noiseMode = { value: 'flat' };
  assert(S.meterNoiseFloorSourceNote({ name: 'note%' }) === '', 'flat mode: no source note');
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__noiseFloor = { value: '0.3' };
  // Cap: k·sigma must never exceed the control's 10-point maximum, or
  // 'within noise' would swallow the entire plot (review #22 item 3).
  // Raw jitter 10 in X at Y=100 re-derives to sigma ~6.6 L* (k·sigma ~13),
  // so the 10 L* clamp must bite.
  S.meterNoiseHistoryStore().set('cap%', { vals: seed([0, 10]) });
  assert(S.meterStepNoiseSigma('cap%') > 5, 'cap fixture: k·sigma would exceed 10');
  assertClose(S.meterEmpiricalNoiseFloorFor({ name: 'cap%' }), 10, 1e-12,
    'empirical floor capped at 10 L*');
  // sigma == 0 (identical raw samples) is NOT a 0-wide floor — it falls
  // back to the flat field (review #22 item 2).
  S.meterNoiseHistoryStore().set('zero%', { vals: seed([0, 0, 0]) });
  assert(S.meterStepNoiseSigma('zero%') === 0, 'zero-scatter fixture');
  assert(S.meterEmpiricalNoiseFloorFor({ name: 'zero%' }) === null,
    'sigma 0 must not produce a 0-wide floor');
  assertClose(S.meterRgbBalanceEffectiveNoiseFloor({ name: 'zero%' }), 0.3, 1e-9,
    'sigma 0 point falls back to the flat floor');
  // No white reference resolvable at judgment time: every re-derivation
  // returns null and the point degrades to the typed fallback instead of
  // mixing scales (round 7).
  globalThis.__whiteRef = null; globalThis.__refNits = 0;
  assert(S.meterStepNoiseSigma('zero%') === null, 'no reference: sigma is null, not a number');
  assert(S.meterEmpiricalNoiseFloorFor({ name: 'note%' }) === null,
    'no reference: empirical floor unavailable, typed fallback');
  globalThis.__whiteRef = neutralRaw(100);
  // Trim invalidation: a WB write drops ONLY that step's scatter.
  S.meterNoiseHistoryStore().set('5%', { vals: seed([0, 0.05]) });
  S.meterInvalidateStepNoise({ name: '45%' });
  assert(S.meterStepNoiseSigma('45%') === null, 'trimmed step: history dropped');
  assert(S.meterStepNoiseSigma('5%') !== null, 'other steps keep their history');
  // Which generic control writes invalidate EVERYTHING (review #22 item 1):
  // measurement-affecting keys yes, picture plumbing no.
  assert(S.meterLgTrimKeyAffectsPatch('whiteBalanceRed') === true, 'WB offset invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('Colour Temp') === true, 'colour temp invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('colorTemperature') === true, 'camelCase color temp invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('colour_temperature') === true, 'snake colour temp invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('brightness') === true, 'brightness invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('contrast') === true, 'contrast invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('backlight') === true, 'backlight invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('blackLevel') === true, 'blackLevel invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('blackLevelAdjust') === true, 'blackLevelAdjust invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('oledLight') === true, 'oledLight invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('gamma') === true, 'gamma invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('energySaving') === true, 'energySaving invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('localDimming') === true, 'localDimming invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('hdrDynamicToneMapping') === true, 'tone mapping invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('eyeComfortMode') === true, 'eye comfort invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('black_frame_insertion') === true, 'BFI invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('colorDepth') === false, 'colorDepth keeps history');
  assert(S.meterLgTrimKeyAffectsPatch('colorGamut') === true, 'gamut selection invalidates (panel white point can move with gamut)');
  assert(S.meterLgTrimKeyAffectsPatch('Gamut') === true, 'bare gamut key invalidates');
  assert(S.meterLgTrimKeyAffectsPatch('sharpness') === false, 'sharpness keeps history');
  assert(S.meterLgTrimKeyAffectsPatch('hdmiRange') === false, 'hdmiRange keeps history');
  assert(S.meterLgTrimKeyAffectsPatch('calibration_mode') === false, 'cal mode keeps history');
  assert(S.meterLgTrimKeyAffectsPatch('') === false, 'empty key keeps history');
  S.meterInvalidateAllStepNoise();
  assert(S.meterStepNoiseSigma('5%') === null, 'panel-wide write wipes all scatter');
  globalThis.__noiseMode = null;
  globalThis.__noiseFloor = null;
  globalThis.__greyRef = null;
});

test('empirical_mode_control_wiring', () => {
  // The mode select must exist, start at Flat, default to flat when missing,
  // and persist with the color prefs; Active() must light up for empirical
  // even with the flat field empty, and AnnotationLive() stays Perceptual-
  // gated in both modes.
  const html = require('fs').readFileSync(require('path').join(__dirname, '..', '..', 'usr', 'share', 'PGenerator', 'webui-body.html'), 'utf8');
  const sel = /<select[^>]*id="meterNoiseFloorMode"[^>]*>([\s\S]*?)<\/select>/.exec(html);
  if (!sel) throw new Error('meterNoiseFloorMode select missing from webui-body.html');
  assert(/value="flat" selected/.test(sel[0]), 'mode select must default to Flat (historic behavior)');
  assert(/value="empirical"/.test(sel[1]), 'empirical option present');
  assert(/onchange="meterOnNoiseFloorModeChange\(\)"/.test(sel[0]), 'mode change must trigger the redraw handler');
  assert(/aria-label=/.test(sel[0]), 'mode select needs an accessible name');
  assert(/rgb_noise_mode/.test(srcText), 'mode must persist in meterSaveColorPrefs');

  globalThis.__noiseMode = null;
  globalThis.__noiseFloor = { value: '' };
  assert(S.meterRgbBalanceNoiseFloorMode() === 'flat', 'missing select -> flat');
  assert(S.meterRgbBalanceNoiseFloorActive() === false, 'flat + empty field: not active');
  globalThis.__noiseMode = { value: 'empirical' };
  assert(S.meterRgbBalanceNoiseFloorActive() === true, 'empirical is active with an empty flat field');
  setFormula({ value: 'absolute' });
  assert(S.meterRgbBalanceNoiseFloorAnnotationLive() === false, 'absolute: annotation never live');
  setFormula({ value: 'perceptual' });
  assert(S.meterRgbBalanceNoiseFloorAnnotationLive() === true, 'perceptual + empirical: live');
  globalThis.__noiseMode = null;
  assert(S.meterRgbBalanceNoiseFloorAnnotationLive() === false, 'perceptual + flat + empty: off');

  // Row status: 'Empirical σ' selected on an empty scatter store behaves
  // exactly like Flat — the row must SAY that instead of leaving the
  // operator to hover every point.
  const statusEl = { style: {}, textContent: 'x' };
  globalThis.__modeStatus = statusEl;
  globalThis.__noiseMode = { value: 'empirical' };
  S.meterNoiseHistoryStore().clear();
  S.meterUpdateNoiseFloorModeStatus();
  assert(statusEl.textContent === '· no scatter — re-read', 'empty store names the repair');
  // Glance text must fit the span's own cap — the first repair string
  // measured 151px against the 121px box and the ellipsis ate the verb
  // (operator saw 're-rea...'). Pin: shorter than the old overflow string.
  assert(statusEl.textContent.length < '· no scatter yet — re-read patches'.length,
    'repair text is shorter than the 22ch-overflowing first version');
  assert(/re-read/i.test(statusEl.title), 'full explanation carried in the title');
  assert(statusEl.style.display === 'inline-block', 'empty-store hint is visible as inline-block (max-width applies)');
  // Store holds ONLY 1-sample points after a first series pass: the repair
  // is 'one more run', not 'no scatter — re-read'.
  S.meterNoiseHistoryStore().clear();
  S.meterNoiseHistoryStore().set('p1a', { vals: [[0, 0, 0]] });
  S.meterNoiseHistoryStore().set('p1b', { vals: [[0.1, 0, 0]] });
  S.meterUpdateNoiseFloorModeStatus();
  assert(statusEl.textContent === '· pass 1 done — re-run', '1-sample store says re-run');
  assert(/one more pass/i.test(statusEl.title), 'pass-1 title explains the next step');
  // Mixed store: measured count leads, title mentions the pending points.
  S.meterNoiseHistoryStore().set('a', { vals: [[0, 0, 0], [0.1, 0, 0]] });
  S.meterUpdateNoiseFloorModeStatus();
  assert(statusEl.textContent === '· 1 point measured', 'one point: singular count');
  S.meterNoiseHistoryStore().set('b', { vals: [[0, 0, 0], [0, 0.1, 0], [0, 0, 0.1]] });
  S.meterNoiseHistoryStore().set('c', { vals: [[0, 0, 0]] });
  S.meterUpdateNoiseFloorModeStatus();
  assert(statusEl.textContent === '· 2 points measured', 'counts only points with >=2 samples');
  assert(statusEl.title.includes('3 steps have 1 reading'),
    'mixed store title reports the pending 1-sample steps (p1a,p1b,c)');
  globalThis.__noiseMode = { value: 'flat' };
  S.meterUpdateNoiseFloorModeStatus();
  assert(statusEl.style.display === 'none', 'flat mode: status hidden');
  // Markup must carry the element the updater writes to, and must NOT make
  // it an aria-live region: the updater rewrites the text on every recorded
  // sample, so a live region re-announces 'N points measured' on every poll
  // during continuous reads (a11y review #22). Title carries the detail.
  const statusTag = /<span[^>]*id="meterNoiseFloorModeStatus"[^>]*>/.exec(html);
  assert(!!statusTag, 'status span exists in the mode row');
  assert(!/aria-live/.test(statusTag[0]), 'status span is not an aria-live region (per-sample rewrites would spam AT)');
  // Rendered-measured pin (live bench): the span's max-width cap was inert
  // because inline boxes ignore max-width, and a clipped tail needs the
  // ellipsis trio. Markup must carry all three + max-width...
  assert(/max-width/.test(statusTag[0]) && /text-overflow:ellipsis/.test(statusTag[0])
    && /overflow:hidden/.test(statusTag[0]) && /white-space:nowrap/.test(statusTag[0]),
    'status span caps with a working ellipsis (max-width+overflow+ellipsis+nowrap)');
  // ...and the updater must reveal it as inline-block (inline ignores
  // max-width; 'block' would force the row to wrap every time).
  const updSrc = extractFunction(srcText, 'meterUpdateNoiseFloorModeStatus');
  assert(/display\s*=\s*text\?'inline-block'\:'none'/.test(updSrc),
    'updater shows the span as inline-block, not inline/block');
  globalThis.__noiseMode = null;
  globalThis.__modeStatus = null;
  S.meterNoiseHistoryStore().clear();
});

test('floor_formatter_prints_as_judged', () => {
  assert(S.meterFormatNoiseFloorValue(0.3) === '0.3', 'typed value prints as typed');
  assert(S.meterFormatNoiseFloorValue(3.0) === '3', 'integral prints without decimals');
  assert(S.meterFormatNoiseFloorValue(0.8451231) === '0.85', 'irrational empirical sigma rounds to 2dp');
  assert(S.meterFormatNoiseFloorValue(0) === 'Off', '0 reads Off');
  assert(S.meterFormatNoiseFloorValue(NaN) === 'Off', 'NaN reads Off');
});

test('noise_analysis_context_switch_wipes_store', () => {
  // Review #22 round 4 P1: the recorder stores meterLiveRgbData OUTPUT, so
  // samples taken under different formulas (or grey-ref modes) are different
  // QUANTITIES. A cross-view pair previously formed a fabricated sigma
  // (bench: Chromaticity->Perceptual between identical readings reached the
  // 10 L* cap; relative->eotf produced a false 2.58 floor). The store must
  // wipe at the view change so no sigma ever spans two analysis contexts.
  // Fresh state for this block (tests share the module store; earlier blocks
  // left samples and nulled stubs behind).
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__noiseFloor = { value: '0.3' };
  globalThis.__recIsGrey = true;
  globalThis.__recIsReal = true;
  S.meterReplaceReadings([]); // default wipe: store empty, refs consistent
  // View A (hcfr): first sample bootstraps the context (no wipe on first).
  globalThis.__sel = { value: 'hcfr' };
  globalThis.__greyRef = 'relative';
  globalThis.__liveBal = { R: 113.83, G: 100, B: 100, gain: 1 };
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.68, timestamp: 1 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 1, 'view A sample stored');
  // Switch formula to Perceptual, then deliver identical XYZ, new timestamp:
  // pre-fix this pair formed a huge sigma; post-fix the store was wiped at
  // the record-time context change and only the NEW sample survives.
  globalThis.__sel = { value: 'perceptual' };
  globalThis.__liveBal = { R: 100.75, G: 100, B: 100, gain: 1 };
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.68, timestamp: 2 }, { name: '10%' });
  const h = S.meterNoiseHistoryStore().get('10%');
  assert(h && h.vals.length === 1, 'formula switch wiped the foreign-view sample');
  assert(S.meterEmpiricalNoiseFloorFor({ name: '10%' }) === null,
    'cross-view pair must NOT produce a floor (single fresh sample -> typed fallback)');
  assertClose(S.meterRgbBalanceEffectiveNoiseFloor({ name: '10%' }), 0.3, 1e-9,
    'effective floor after view switch is the typed value');
  // Same-sample-count repeat under the SAME view still accumulates (the
  // wipe keys on context, not on every record).
  globalThis.__liveBal = { R: 100.25, G: 100, B: 100, gain: 1 };
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.6801, timestamp: 3 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 2, 'same-view second sample accumulates');
  // Grey-ref mode is part of the context: relative->eotf between samples
  // wipes too (the second bench-reproduced fabrication vector). Distinct
  // XYZ: re-sending the previous triple would hit the re-delivery dedupe
  // and never reach the context check.
  globalThis.__greyRef = 'eotf';
  globalThis.__liveBal = { R: 102.58, G: 100, B: 100, gain: 1 };
  S.meterRecordReadingNoise({ X: 0.61, Y: 0.61, Z: 0.69, timestamp: 4 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 1,
    'grey-ref switch wiped the previous-mode samples');
  // Cleanup: leave the module store empty and the context unset so later
  // tests' bootstrap assumptions (first record seeds context silently)
  // and store-state assertions hold regardless of block order.
  S.meterReplaceReadings([]);
  globalThis.__sel = null; globalThis.__greyRef = null;
  globalThis.__noiseMode = null; globalThis.__noiseFloor = null;
  globalThis.__liveBal = null;
});

test('target_gamma_edit_wipes_scatter_real_calc', () => {
  // Review #22 round 5 P1: the round-4 fingerprint keyed on formula|grey-ref
  // only. Target Gamma is NOT in that pair yet rgbBalanceLstar's TARGET
  // depends on it, so a live gamma edit 2.2->2.4 between two identical
  // continuous reads folded the L* target shift into sigma (bench:
  // perceptual|eotf, 100-nit white, 10% patch -> 3.08 L* fabricated floor,
  // all channels wrongly 'within noise'). This test runs the REAL balance
  // math (meterLiveRgbData -> rgbBalanceLstar via the __realCalc branch) —
  // the stubbed-balance blind spot named in the review is what hid both
  // round-4 and round-5 variants.
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__noiseFloor = { value: '0.3' };
  globalThis.__sel = { value: 'perceptual' };
  globalThis.__greyRef = 'eotf';
  globalThis.__whiteRef = { X: 100, Y: 100, Z: 114 };
  globalThis.__realCalc = true;
  globalThis.__gammaSel = '2.2';
  globalThis.__targetGammaExp = 2.2;
  S.meterReplaceReadings([]); // wipe store, seed refs
  // Sample 1 under gamma 2.2 (first record seeds the context silently).
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.68, timestamp: 10, ire: 10 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 1, 'gamma-2.2 sample stored');
  // Operator edits Target Gamma to 2.4 (the dropdown handler regrades the
  // live series; continuous reads keep running). Identical XYZ, new ts.
  globalThis.__gammaSel = '2.4';
  globalThis.__targetGammaExp = 2.4;
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.68, timestamp: 11, ire: 10 }, { name: '10%' });
  const h = S.meterNoiseHistoryStore().get('10%');
  assert(h && h.vals.length === 1, 'target-gamma edit wiped the pre-edit sample');
  assert(S.meterEmpiricalNoiseFloorFor({ name: '10%' }) === null,
    'cross-gamma pair must NOT produce an empirical floor (single fresh sample)');
  assertClose(S.meterRgbBalanceEffectiveNoiseFloor({ name: '10%' }), 0.3, 1e-9,
    'effective floor after a gamma edit is the typed value, not a fabricated one');
  // Same-context accumulation still works and the real math produces a
  // genuine (finite) floor path: a distinct reading under the SAME gamma
  // adds a second sample.
  S.meterRecordReadingNoise({ X: 0.602, Y: 0.601, Z: 0.682, timestamp: 12, ire: 10 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 2,
    'same-gamma repeat accumulates through the real balance calc');
  // Cleanup: empty store + unset context so later blocks reseed cleanly.
  S.meterReplaceReadings([]);
  globalThis.__realCalc = false; globalThis.__gammaSel = null;
  globalThis.__targetGammaExp = null; globalThis.__whiteRef = null;
  globalThis.__sel = null; globalThis.__greyRef = null;
  globalThis.__noiseMode = null; globalThis.__noiseFloor = null;
});

test('gamut_and_whitepoint_edits_wipe_scatter', () => {
  // Round 5 P1 (companion vectors): the same live-series-edit class applies
  // to the analysis gamut (the lin-RGB matrix) and the target white point
  // (custom-D65 fields). Deviations recorded under two matrices/targets are
  // different quantities. __liveBal stays constant here, so ANY wipe can
  // only come from the fingerprint widening — exactly what is pinned.
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__noiseFloor = { value: '0.3' };
  globalThis.__sel = { value: 'perceptual' };
  globalThis.__greyRef = 'relative';
  globalThis.__liveBal = { R: 100.5, G: 100, B: 100, gain: 1 };
  S.meterReplaceReadings([]);
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.68, timestamp: 20 }, { name: '10%' });
  const prevGamut = S.setGamutKey('p3'); // Target Colorspace edit
  S.meterRecordReadingNoise({ X: 0.601, Y: 0.601, Z: 0.681, timestamp: 21 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 1,
    'analysis-gamut edit wiped the pre-edit sample');
  S.meterReplaceReadings([]);
  // White point: custom-D65 fields edited between identical-balance reads
  // (fresh segment: returning to a previous fingerprint legitimately wipes
  // the foreign-context samples too, so each vector starts from empty).
  S.meterRecordReadingNoise({ X: 0.602, Y: 0.602, Z: 0.682, timestamp: 22 }, { name: '10%' });
  globalThis.__wpOverride = { x: 0.3137, y: 0.3278, X: 0.9555, Y: 1.0, Z: 1.0760 }; // D50
  S.meterRecordReadingNoise({ X: 0.603, Y: 0.603, Z: 0.683, timestamp: 23 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 1,
    'target-white-point edit wiped the previous-target samples');
  S.meterReplaceReadings([]);
  S.setGamutKey(prevGamut); // restore sandbox gamut; store is empty so the restore-wipe is inert
  globalThis.__wpOverride = null; globalThis.__sel = null;
  globalThis.__greyRef = null; globalThis.__noiseMode = null;
  globalThis.__noiseFloor = null; globalThis.__liveBal = null;
});

test('reference_refresh_reconciles_instead_of_wiping', () => {
  // Review #22 round 7 REPLACES the round-6 blanket-reset design. Round 6
  // keyed the resolved peak/black floats into the fingerprint: any drift in
  // the measured white wiped every step (the run-the-series-twice workflow
  // could never accumulate), and a manual Target White masked the
  // normalization scale (false floors). New contract: raw samples are
  // RETAINED across reference/target-level changes, and sigma re-derives
  // them under the current common reference so (a) identical patch XYZ
  // always recomputes to identical deviation -> sigma 0 -> typed fallback
  // (no fabricated floor), and (b) genuine scatter still accumulates even
  // when white drifts 0.1% between runs.
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__noiseFloor = { value: '0.3' };
  globalThis.__sel = { value: 'perceptual' };
  globalThis.__greyRef = 'relative';
  globalThis.__realCalc = false;
  globalThis.__targetWhite = { useMeasured: true, value: null };
  globalThis.__targetBlack = { useMeasured: true, value: null };
  globalThis.__blackY = 0;
  S.meterReplaceReadings([]);
  // Vector 1 — measured white drifts 100 -> 100.1 -> 100.2 across three
  // 'runs' of the same patch (the reviewer's series-repeat repro). Samples
  // must ACCUMULATE 1 -> 2 -> 3, and the same XYZ must stay at sigma 0.
  globalThis.__whiteRef = neutralRaw(100);
  const patch = (ts) => Object.assign(neutralRaw(10), { timestamp: ts });
  S.meterRecordReadingNoise(patch(40), { name: '10%' });
  globalThis.__whiteRef = neutralRaw(100.1);
  S.meterRecordReadingNoise(patch(41), { name: '10%' });
  globalThis.__whiteRef = neutralRaw(100.2);
  S.meterRecordReadingNoise(patch(42), { name: '10%' });
  const h = S.meterNoiseHistoryStore().get('10%');
  assert(h && h.vals.length === 3,
    'white-drift repeat runs ACCUMULATE samples (round-6 wiped at run 2)');
  assert(S.meterEmpiricalNoiseFloorFor({ name: '10%' }) === null,
    'identical patches under drifted white give sigma 0 -> typed fallback');
  assertClose(S.meterRgbBalanceEffectiveNoiseFloor({ name: '10%' }), 0.3, 1e-9,
    'drift-reconciled point uses the typed floor, not a fabricated one');
  // Vector 2 — manual Target White 100 -> 200 between identical reads
  // (round-6 P2's false 0.096 floor vector): no wipe, sigma 0, typed floor.
  S.meterReplaceReadings([]);
  globalThis.__targetWhite = { useMeasured: false, value: 100 };
  globalThis.__whiteRef = neutralRaw(100);
  S.meterRecordReadingNoise(patch(50), { name: '10%' });
  globalThis.__targetWhite = { useMeasured: false, value: 200 };
  S.meterRecordReadingNoise(patch(51), { name: '10%' });
  const h2 = S.meterNoiseHistoryStore().get('10%');
  assert(h2 && h2.vals.length === 2, 'Target White edit RETAINS raw samples');
  assert(S.meterEmpiricalNoiseFloorFor({ name: '10%' }) === null,
    'cross-level identical patches re-derive to sigma 0 — no fabricated floor');
  // Vector 3 — re-measured white 100 -> 110 under a MANUAL Target White
  // (round-6 P2 exactly: fingerprint-free scale move). Raw samples retained,
  // re-derived under the current 110 reference -> sigma 0 -> typed fallback.
  S.meterReplaceReadings([]);
  globalThis.__whiteRef = neutralRaw(100);
  S.meterRecordReadingNoise(patch(60), { name: '10%' });
  globalThis.__whiteRef = neutralRaw(110);
  S.meterRecordReadingNoise(patch(61), { name: '10%' });
  const h3 = S.meterNoiseHistoryStore().get('10%');
  assert(h3 && h3.vals.length === 2, 're-measured white RETAINS raw samples (manual TW)');
  assert(S.meterEmpiricalNoiseFloorFor({ name: '10%' }) === null,
    'measured-reference move re-derives to sigma 0 — the round-6 0.096 floor is gone');
  // Genuine scatter under a drifting reference: a real chromaticity repeat
  // spread still produces its k·sigma floor, computed under the FINAL
  // common reference for every sample.
  S.meterReplaceReadings([]);
  globalThis.__targetWhite = { useMeasured: true, value: null };
  globalThis.__whiteRef = neutralRaw(100);
  const a = Object.assign({ X: FIX_WP.X * 10 + 0.004, Y: 10, Z: FIX_WP.Z * 10 }, { timestamp: 70 });
  globalThis.__whiteRef = neutralRaw(100.3); // drift between the two reads
  const b = Object.assign({ X: FIX_WP.X * 10 - 0.004, Y: 10, Z: FIX_WP.Z * 10 }, { timestamp: 71 });
  S.meterRecordReadingNoise(a, { name: '10%' });
  S.meterRecordReadingNoise(b, { name: '10%' });
  const sig = S.meterStepNoiseSigma('10%');
  assert(sig > 0, 'genuine scatter survives a reference refresh');
  assertClose(sig, expectedSigmaOf([a, b]), 1e-9,
    'sigma is the stdev of deviations re-derived under the CURRENT reference');
  // Cleanup.
  S.meterReplaceReadings([]);
  globalThis.__targetWhite = null; globalThis.__targetBlack = null;
  globalThis.__blackY = null; globalThis.__whiteRef = null;
  globalThis.__sel = null; globalThis.__greyRef = null;
  globalThis.__noiseMode = null; globalThis.__noiseFloor = null;
});
test('panel_technology_and_profile_wipe_scatter', () => {
  // Review #22 round 5 P2: changing Display Type resets Meter Profile
  // (CCSS) programmatically — no change event fires — so the CCSS handler's
  // invalidation never runs and samples survive a correction-profile change
  // (bench: oled_generic->lcd_wled with No Correction->Auto kept both
  // samples and their 0.0828 floor). The fingerprint's tech+ccss tokens
  // catch the reset at record time even with no event; the handler call
  // (structural pin below) wipes eagerly on the user gesture.
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__noiseFloor = { value: '0.3' };
  globalThis.__sel = { value: 'perceptual' };
  globalThis.__greyRef = 'relative';
  globalThis.__liveBal = { R: 100.5, G: 100, B: 100, gain: 1 };
  globalThis.__techEl = { value: 'oled_generic' };
  globalThis.__ccssEl = { value: '' };
  S.meterReplaceReadings([]);
  S.meterRecordReadingNoise({ X: 0.6, Y: 0.6, Z: 0.68, timestamp: 30 }, { name: '10%' });
  S.meterRecordReadingNoise({ X: 0.601, Y: 0.601, Z: 0.681, timestamp: 31 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 2, 'two samples accumulate under oled_generic');
  // The technology handler's reset: select value flips AND ccss.value=''
  // lands without any event. Next record must see a new fingerprint.
  globalThis.__techEl.value = 'lcd_wled';
  globalThis.__ccssEl.value = '';
  S.meterRecordReadingNoise({ X: 0.602, Y: 0.602, Z: 0.682, timestamp: 32 }, { name: '10%' });
  const h = S.meterNoiseHistoryStore().get('10%');
  assert(h && h.vals.length === 1, 'technology change wiped the previous-technology samples');
  assert(S.meterEmpiricalNoiseFloorFor({ name: '10%' }) === null,
    'first reading after the tech change uses the typed fallback, not carried-over scatter');
  // An explicit CCSS selection alone (same technology) also changes the
  // fingerprint — the correction curve is a different quantity.
  S.meterRecordReadingNoise({ X: 0.603, Y: 0.603, Z: 0.683, timestamp: 33 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 2, 'same-configuration repeat accumulates');
  globalThis.__ccssEl.value = 'custom_myccss.ccss';
  S.meterRecordReadingNoise({ X: 0.604, Y: 0.604, Z: 0.684, timestamp: 34 }, { name: '10%' });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 1,
    'explicit CCSS selection wiped the Auto-profile samples');
  S.meterReplaceReadings([]);
  globalThis.__techEl = null; globalThis.__ccssEl = null;
  globalThis.__sel = null; globalThis.__greyRef = null;
  globalThis.__noiseMode = null; globalThis.__noiseFloor = null;
  globalThis.__liveBal = null;
});

test('noise_fingerprint_members_and_tech_handler', () => {
  // Structural pins for the round-5 fix: the fingerprint string carries the
  // gamma, gamut, white-point, technology and profile members; the Display
  // Type handler invalidates scatter directly (its CCSS reset fires no
  // event, so the record-time fingerprint alone would defer the wipe).
  const ctxSrc = extractFunction(srcText, 'meterNoiseAnalysisContextString');
  for (const tok of ['meterGreyTargetGammaSelection', 'meterAnalysisGamutKey', 'meterTargetWhitePoint', 'meterDisplayType', 'meterCcssProfile']) {
    assert(ctxSrc.includes(tok), 'fingerprint includes ' + tok);
  }
  // Fingerprint values actually change with the controls (behavior, through
  // the sandbox): same formula/grey-ref, gamma edit -> different string.
  globalThis.__sel = { value: 'perceptual' };
  globalThis.__greyRef = 'relative';
  globalThis.__gammaSel = '2.2';
  const c1 = S.meterNoiseAnalysisContextString();
  globalThis.__gammaSel = '2.4';
  const c2 = S.meterNoiseAnalysisContextString();
  assert(c1 !== c2, 'fingerprint string changes when the target gamma changes');
  globalThis.__gammaSel = '2.2';
  assert(S.meterNoiseAnalysisContextString() === c1, 'fingerprint is stable for identical controls');
  globalThis.__gammaSel = null; globalThis.__sel = null; globalThis.__greyRef = null;
  // Handler pin: the Display Type change handler calls the invalidation.
  const techIdx = wsText.indexOf("meterDisplayTypeEl.addEventListener('change'");
  assert(techIdx >= 0, 'Display Type handler anchor present');
  const techBlock = wsText.slice(techIdx, wsText.indexOf('ccssFileInput', techIdx));
  assert(techBlock.includes('meterInvalidateAllStepNoise'),
    'Display Type change invalidates all scatter directly (its CCSS reset fires no event)');
});

test('round7_raw_store_and_no_level_wipe', () => {
  // Review #22 round 7 structural pins for the raw-sample re-architecture:
  // 1) the record path stores RAW readings (reading.X/Y/Z), NOT
  //    meterLiveRgbData deviations;
  // 2) the fingerprint carries NO target-level members (round-6 tw/tbk are
  //    removed — reference drift must reconcile, not wipe);
  // 3) meterSetTargetLevels no longer syncs/wipes (edits reconcile through
  //    the sigma re-derivation instead of erasing measured repeatability).
  const recSrc = extractFunction(srcText, 'meterRecordReadingNoise');
  assert(/const X=Number\(reading\.X\)/.test(recSrc) && recSrc.includes('h.vals.push(sample)'),
    'record stores raw XYZ readings');
  assert(!recSrc.includes('meterLiveRgbData'),
    'record no longer derives deviations through meterLiveRgbData');
  const sigSrc = extractFunction(srcText, 'meterStepNoiseSigma');
  assert(sigSrc.includes('meterNoiseSampleDeviation'),
    'sigma re-derives sample deviations before taking the scatter');
  const ctxSrc = extractFunction(srcText, 'meterNoiseAnalysisContextString');
  for (const gone of ['meterTargetWhiteLevel', 'meterTargetBlackLevel', 'meterNoiseTargetPeakY', 'meterNoiseResolvedBlackY']) {
    assert(!ctxSrc.includes(gone), 'fingerprint no longer keys ' + gone + ' (reconciliation replaced wiping)');
  }
  const setSrc = extractFunction(srcText, 'meterSetTargetLevels');
  assert(!setSrc.includes('meterSyncNoiseAnalysisContext'),
    'meterSetTargetLevels no longer wipes — level edits reconcile through re-derivation');
  // Behavior: a recorded sample carries the fields the re-derivation needs.
  globalThis.__noiseMode = { value: 'empirical' };
  globalThis.__greyRef = 'relative';
  globalThis.__whiteRef = neutralRaw(100);
  S.meterReplaceReadings([]);
  S.meterRecordReadingNoise({ X: 95.05, Y: 100, Z: 108.90, timestamp: 5, ire: 100, r_code: 900 }, { name: '100%' });
  const s0 = S.meterNoiseHistoryStore().get('100%').vals[0];
  assert(s0 && s0.X === 95.05 && s0.Y === 100 && s0.Z === 108.90 && s0.ire === 100 && s0.r_code === 900,
    'sample keeps raw XYZ + IRE slot + wire code for the re-derivation');
  S.meterReplaceReadings([]);
  globalThis.__noiseMode = null; globalThis.__greyRef = null; globalThis.__whiteRef = null;
});

test('view_change_handlers_sync_noise_context', () => {
  // The record-time check only fires on the NEXT reading; between the switch
  // and that reading, previously stored floors would still annotate (P1 fix
  // must be live at the handler too, not only deferred to record time).
  const formulaSrc = extractFunction(srcText, 'meterOnRgbBalanceFormulaChange');
  assert(formulaSrc.includes('meterSyncNoiseAnalysisContext()'),
    'formula-change handler syncs (wipes on change) the noise analysis context');
  const greySrc = extractFunction(srcText, 'meterOnGreyRefChange');
  assert(greySrc.includes('meterSyncNoiseAnalysisContext()'),
    'grey-ref handler syncs the noise analysis context');
});

test('meter_port_and_ccss_invalidate_scatter', () => {
  // Review #22 round 4 P2: instrument and correction profile are
  // measurement-context changes that do NOT replace the readings array, so
  // the meterReplaceReadings wipe never fires — both handlers must call
  // meterInvalidateAllStepNoise or a new meter/profile interprets systematic
  // differences as its own repeatability.
  const portIdx = wsText.indexOf('const meterMeasurementPortEl=document.getElementById');
  assert(portIdx >= 0, 'meter port handler anchor present');
  const portBlock = wsText.slice(portIdx, portIdx + 1500);
  assert(portBlock.includes('meterInvalidateAllStepNoise'),
    'measurement-port change invalidates all scatter');
  const ccssFn = wsText.slice(wsText.indexOf('function meterOnCcssProfileChange'));
  const ccssBody = ccssFn.slice(0, ccssFn.indexOf('\nfunction '));
  assert(ccssBody.includes('meterInvalidateAllStepNoise'),
    'CCSS profile change invalidates all scatter');
});

test('noise_band_segments_at_zero_floor_points', () => {
  // Review #22 round 4 P2: a point whose effective floor is 0 must break the
  // band into segments — one polygon spanning a zero-floor point shaded a
  // band over a point whose own verdict was 'off'. Structural pin on
  // drawRGBChart: segment accumulation + a break at !(dev>0).
  const idx = wsText.indexOf('function drawRGBChart(');
  assert(idx >= 0, 'drawRGBChart anchor present');
  const body = wsText.slice(idx, wsText.indexOf('\nconst rPts=[]', idx));
  assert(body.includes('const zoneSegments=[]') && body.includes('zoneSegments.forEach(zone=>'),
    'band renders as segments, one polygon per contiguous floored run');
  assert(/if\(!\(dev>0\)\)\{ if\(zoneSeg\.length>1\) zoneSegments\.push\(zoneSeg\); zoneSeg=\[\]; return; \}/.test(body),
    'zero-floor point closes the current segment (gap stays unshaded)');
});

// ---------------------------------------------------------------------------
// Report — machine-readable single JSON line; t/rgb_balance_formula.t
// (prove harness) decodes it into TAP assertions. Keep stdout JSON-only.
// ---------------------------------------------------------------------------
console.log(JSON.stringify({ passed: passed, failed: failed, results: results }));
process.exit(failed ? 1 : 0);
