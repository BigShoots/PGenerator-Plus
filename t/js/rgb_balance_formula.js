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
  'meterNoiseModelKey',
  'meterActiveNoiseModel',
  'meterNoiseAveragedReads',
  'meterModelSigmaY',
  'meterLstarSlope',
  'meterRgbBalanceModelNoise',
  'meterRgbBalanceNoiseSource',
  'meterRgbBalanceNoiseFloorActive',
  'meterRgbBalanceNoiseFloorAnnotationLive',
  'meterFormatNoiseFloorValue',
  'meterRgbBalanceNoiseFlags',
  'meterRgbBalanceNoiseNote',
  'meterRgbBalanceNoiseMax',
  'meterRgbBalanceNoiseBand',
  'meterRobustSigma',
  'meterNoiseHistoryStore',
  'meterSyncNoiseAnalysisContext',
  'meterNoiseAnalysisContextString',
  'meterNoiseSampleDeviation',
  'meterStepNoiseKey',
  'meterRecordReadingNoise',
  'meterReplaceReadings',
  'meterRebuildReadingsIndex',
  'meterStepNoiseSigma',
  'meterUpdateNoiseFloorModeStatus',
  'meterInvalidateStepNoise',
  'meterInvalidateAllStepNoise',
  'meterLgTrimKeyAffectsPatch',
  'meterRgbBalanceOffScaleDir',
  'meterRgbBalanceWithinNoise',
  'meterUpdateNoiseFloorControlAvailability',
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
// Pull a module-level const statement out of the source verbatim.
function extractModuleConst(src, name) {
  const re = new RegExp('^const ' + name + '=[^;]*?;', 'ms');
  const m = re.exec(src);
  if (!m) throw new Error('module const not found: ' + name);
  return m[0];
}
const MODULE_CONSTS = ['METER_NOISE_K', 'METER_NOISE_MODELS', 'METER_NOISE_HISTORY_MAX', 'METER_NOISE_MIN_BURST', 'METER_NOISE_BURST_GAP_MS']
  .map((n) => extractModuleConst(srcText, n)).join(String.fromCharCode(10));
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
// __noiseMode drives the meter-noise source select (auto/measured/off).
// Module-level consts/lets the extracted functions close over are pulled from
// the SOURCE text below (extractModuleConst), never restated, so a constant
// change cannot leave the sandbox on a stale copy.
__MODULE_CONSTS__
let meterNoiseHistory = null;
let meterNoiseLastKey = '';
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
const document = { getElementById: (id) => {
  if (id === 'meterNoiseFloorMode') {
    return (typeof globalThis.__noiseMode !== 'undefined' && globalThis.__noiseMode) || null;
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
} , querySelectorAll: () => [] };
// meterNoiseFloorMode routes to __noiseMode; it must NOT fall through to
// __sel, or a formula stub value would parse as a noise source.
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
// Shared formula-change redraw path, counted on globalThis.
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
  STUBS.replace('__MODULE_CONSTS__', MODULE_CONSTS) + '\n' + snippets.join('\n') + "\n return {" + FN_NAMES.join(', ') + ", setGamutKey};"
);
const S = sandboxFactory();

// ---------------------------------------------------------------------------
// Test infrastructure
// ---------------------------------------------------------------------------
let passed = 0, failed = 0;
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
// Raw-sample fixtures. record() stores RAW readings and sigma re-derives
// each sample's plotted deviation through the extracted rgbBalance
// dispatcher against the CURRENT reference (tests use the Absolute view, so
// the plotted deviation is the unweighted L* deviation). In relative mode the
// target is always the wp chromaticity lifted to the measured Y (the ire
// branch and the no-ire branch coincide there), so with Y === whiteRef.Y the
// deviation reduces to pure chromaticity error against wp — reproduced here
// INDEPENDENTLY of rgbBalanceLstar's control flow (inline BT.709 rows + the
// extracted ynToLstar).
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
// Robust per-channel σ (1.4826 x MAD) over raw samples, computed from the
// independent preGainDev above (the Absolute view plots exactly that).
function robustSigmaRef(list) {
  const v = list.slice().sort((a, b) => a - b);
  const med = (a) => { const m = a.length >> 1; return a.length % 2 ? a[m] : (a[m - 1] + a[m]) / 2; };
  const c = med(v);
  return 1.4826 * med(v.map((x) => Math.abs(x - c)).sort((a, b) => a - b));
}
function expectedSigmasOf(raws) {
  const devs = raws.map(preGainDev);
  return [0, 1, 2].map((ci) => robustSigmaRef(devs.map((d) => d[ci])));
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

// The active-state tooltip is authored in webui-body.html and cached by the
// availability function on first run (single-source copy). Harness label
// stubs carry an authored title, as every real page does.
const AUTHORED_TITLE = 'Perceptual noise floor tooltip: shadow gain applies.';
function noiseLabelStub() { return { style: {}, title: AUTHORED_TITLE, dataset: {} }; }
test('balance_results_carry_noise_basis', () => {
  // The real balance cores attach what the meter-noise conversion needs:
  // L* views carry each channel's normalized value relative to the SAME white
  // the plotted value used; the Chromaticity view carries the patch Y. The
  // band then follows the active view's plotted units (generic model in this
  // sandbox: no measurement meter is selected).
  globalThis.__noiseMode = { value: 'auto' };
  const ire = 10;
  const rd = neutralWP(ire);
  setFormula({ value: 'perceptual' });
  const per = S.rgbBalance(rd, WHITE_REF, 'relative', null);
  assert(per.noiseBasis && per.noiseBasis.kind === 'lstar', 'perceptual result carries an L* basis');
  assertClose(per.noiseBasis.whiteY, WHITE_Y, 1e-12, 'basis white is the chart white');
  assertClose(per.noiseBasis.Y, rd.Y, 1e-12, 'basis Y is the patch Y');
  per.noiseBasis.lin.forEach((v) => assertClose(v, rd.Y / WHITE_Y, 1e-5, 'neutral channel value is ~Y/Ywhite'));
  const band = S.meterRgbBalanceNoiseBand(per, rd);
  const m = { a: 0.005, b: 0.004 }; // generic model
  const yn = per.noiseBasis.lin[0]; // red channel's own level (10% IRE sits below the CIE knee)
  const slope = yn <= 0.008856451679 ? 903.2963 : (116 / 3) * Math.pow(yn, -2 / 3);
  const want = 2 * slope * (m.a + m.b * rd.Y) / WHITE_Y * per.gain;
  assertClose(band.R, want, 1e-9, 'perceptual band = k * dL*/dYn * sigma/Ywhite * gain');
  setFormula({ value: 'absolute' });
  const abs = S.rgbBalance(rd, WHITE_REF, 'relative', null);
  assertClose(S.meterRgbBalanceNoiseBand(abs, rd).G, want / per.gain, 1e-9, 'absolute view: same band without the shadow gain');
  setFormula({ value: 'hcfr' });
  const hc = S.rgbBalance(neutralD65(ire), WHITE_REF, 'relative', null);
  assert(hc.noiseBasis && hc.noiseBasis.kind === 'pct', 'chromaticity result carries a percent basis');
  assertClose(S.meterRgbBalanceNoiseBand(hc, rd).B, 2 * (m.a + m.b * rd.Y) / rd.Y * 100, 1e-9, 'chromaticity band = k * sigma/Y * 100');
  // noChroma (zero light) has no band in any view.
  const dark = S.rgbBalance({ ire: 0, X: 0, Y: 0, Z: 0 }, WHITE_REF, 'relative', null);
  assert(S.meterRgbBalanceNoiseBand(dark, { ire: 0 }) === null, 'zero-light patch has no band');
  globalThis.__noiseMode = { value: 'off' };
  assert(S.meterRgbBalanceNoiseBand(abs, rd) === null, 'Off: no band');
  setFormula(null);
  globalThis.__noiseMode = null;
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

function fakePresetBtn(value) {
  return { dataset: { value }, style: {}, _pressed: null, setAttribute(k, v) { if (k === 'aria-pressed') this._pressed = v; } };
}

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
`;
// The column renderer formats each entry's already-resolved half-width with
// the real webui-app.js formatter (extracted, not mirrored).
const wsColumnHtml = new Function(
  WS_STUBS + '\n' + extractFunction(srcText, 'meterFormatNoiseFloorValue') + '\n'
  + extractFrom(wsText, 'meterGreyTvColumnHtml') + '\n return meterGreyTvColumnHtml;'
)();

function wsColumn(entry, readOnly) {
  return wsColumnHtml('R', 'R', '#f44', 50, entry, 5, false, !!readOnly);
}

test('html_live_column_noise_fill_dims_and_explains', () => {
  // The title names the entry's own half-width (liveEntry.floor, plotted
  // units) and where it came from (liveEntry.floorNote).
  const noise = wsColumn({ v: 0.1, labelV: 100.1, showPlus: true, noise: true, floor: 0.5, floorNote: 'model: i1Display Pro family, k=2' });
  assert(noise.includes('opacity:.45'), 'within-noise fill dims');
  assert(noise.includes('title="Deviation is within meter noise'), 'dimmed fill carries hover explanation');
  assert(noise.includes('±0.50, model: i1Display Pro family, k=2'), 'explanation names the half-width and its source');
  const small = wsColumn({ v: 0.03, labelV: 100.03, showPlus: true, noise: true, floor: 0.0384, floorNote: 'measured n=5, k=2' });
  assert(small.includes('±0.038, measured n=5'), 'sub-0.1 half-width keeps two significant figures');
  const bright = wsColumn({ v: 2, labelV: 102, showPlus: true, noise: false });
  assert(!bright.includes('opacity:.45'), 'bright fill untouched');
  assert(!bright.includes('meter noise'), 'bright fill has no noise title');
  const nullEntry = wsColumn(null);
  assert(nullEntry.includes('display:none'), 'null entry stays hidden');
});

test('html_live_column_readonly_variant_also_carries_noise_title', () => {
  const ro = wsColumn({ v: 0.05, labelV: 100.05, showPlus: true, noise: true, floor: 0.3 }, true);
  assert(ro.includes('is-readonly'), 'readonly variant rendered');
  assert(ro.includes('opacity:.45'), 'readonly within-noise fill dims');
  assert(ro.includes('within meter noise'), 'readonly dimmed fill carries hover explanation');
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
  assert(body.includes('within meter noise'), 'title text explains the meter noise');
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

test('noise_analysis_context_switch_wipes_store', () => {
  // Review #22 round 4 P1: the recorder stores meterLiveRgbData OUTPUT, so
  // samples taken under different formulas (or grey-ref modes) are different
  // QUANTITIES. A cross-view pair previously formed a fabricated sigma
  // (bench: Chromaticity->Perceptual between identical readings reached the
  // 10 L* cap; relative->eotf produced a false 2.58 floor). The store must
  // wipe at the view change so no sigma ever spans two analysis contexts.
  // Fresh state for this block (tests share the module store; earlier blocks
  // left samples and nulled stubs behind).
  globalThis.__noiseMode = { value: 'measured' };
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
  assert(S.meterStepNoiseSigma('10%') === null,
    'cross-view pair must NOT produce a floor (single fresh sample -> typed fallback)');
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
  globalThis.__noiseMode = null;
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
  globalThis.__noiseMode = { value: 'measured' };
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
  assert(S.meterStepNoiseSigma('10%') === null,
    'cross-gamma pair must NOT produce an empirical floor (single fresh sample)');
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
  globalThis.__noiseMode = null;
});

test('gamut_and_whitepoint_edits_wipe_scatter', () => {
  // Round 5 P1 (companion vectors): the same live-series-edit class applies
  // to the analysis gamut (the lin-RGB matrix) and the target white point
  // (custom-D65 fields). Deviations recorded under two matrices/targets are
  // different quantities. __liveBal stays constant here, so ANY wipe can
  // only come from the fingerprint widening — exactly what is pinned.
  globalThis.__noiseMode = { value: 'measured' };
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
  globalThis.__liveBal = null;
});

test('reference_refresh_reconciles_instead_of_wiping', () => {
  // Raw samples are RETAINED across reference/target-level changes and the
  // spread re-derives them under the current common reference, so identical
  // patch XYZ always recomputes to identical deviation (spread 0 -> the band
  // stays at the model) and genuine scatter still accumulates when white
  // drifts between reads. Absolute formula: gain 1, so the plotted deviation
  // equals the independent preGainDev fixture.
  globalThis.__noiseMode = { value: 'measured' };
  globalThis.__sel = { value: 'absolute' };
  globalThis.__greyRef = 'relative';
  globalThis.__realCalc = false;
  globalThis.__targetWhite = { useMeasured: true, value: null };
  globalThis.__targetBlack = { useMeasured: true, value: null };
  globalThis.__blackY = 0;
  S.meterReplaceReadings([]);
  // Vector 1 — measured white drifts 100 -> 100.3 across a 5-read burst of
  // one patch: samples ACCUMULATE and identical XYZ re-derives to spread 0.
  const patch = (ts) => Object.assign(neutralRaw(10), { timestamp: ts });
  [100, 100.1, 100.2, 100.3, 100.3].forEach((w, i) => {
    globalThis.__whiteRef = neutralRaw(w);
    S.meterRecordReadingNoise(patch(40 + i), { name: '10%' });
  });
  const h = S.meterNoiseHistoryStore().get('10%');
  assert(h && h.vals.length === 5, 'white-drift repeat reads ACCUMULATE samples');
  const s0 = S.meterStepNoiseSigma('10%');
  assert(s0 && s0.n === 4 && s0.sigma.every((v) => v === 0),
    'identical patches under drifted white re-derive to zero spread (first read dropped as warm-up)');
  // Vector 2 — manual Target White 100 -> 200 inside a burst: no wipe.
  S.meterReplaceReadings([]);
  globalThis.__whiteRef = neutralRaw(100);
  [100, 200, 200, 200].forEach((tw, i) => {
    globalThis.__targetWhite = { useMeasured: false, value: tw };
    S.meterRecordReadingNoise(patch(50 + i), { name: '10%' });
  });
  assert(S.meterNoiseHistoryStore().get('10%').vals.length === 4, 'Target White edit RETAINS raw samples');
  assert(S.meterStepNoiseSigma('10%').sigma.every((v) => v === 0),
    'cross-level identical patches re-derive to zero spread — no fabricated floor');
  // Genuine scatter under a drifting reference: the robust per-channel σ of
  // the deviations re-derived under the FINAL common reference.
  S.meterReplaceReadings([]);
  globalThis.__targetWhite = { useMeasured: true, value: null };
  const dx = [0.03, 0.004, -0.004, 0.002, -0.001];
  const raws = dx.map((d, i) => ({ X: FIX_WP.X * 10 + d, Y: 10, Z: FIX_WP.Z * 10, timestamp: 70 + i }));
  raws.forEach((r, i) => {
    globalThis.__whiteRef = neutralRaw(100 + 0.1 * i); // drift between reads
    S.meterRecordReadingNoise(r, { name: '10%' });
  });
  const sig = S.meterStepNoiseSigma('10%');
  const want = expectedSigmasOf(raws.slice(1));
  assert(sig && sig.n === 4, 'burst of 5 uses 4 samples');
  sig.sigma.forEach((v, ci) => assertClose(v, want[ci], 1e-9, 'channel ' + ci + ' robust σ under the current reference'));
  assert(sig.sigma[0] > 0, 'genuine scatter survives a reference refresh');
  // Cleanup.
  S.meterReplaceReadings([]);
  globalThis.__targetWhite = null; globalThis.__targetBlack = null;
  globalThis.__blackY = null; globalThis.__whiteRef = null;
  globalThis.__sel = null; globalThis.__greyRef = null;
  globalThis.__noiseMode = null;
});

test('panel_technology_and_profile_wipe_scatter', () => {
  // Review #22 round 5 P2: changing Display Type resets Meter Profile
  // (CCSS) programmatically — no change event fires — so the CCSS handler's
  // invalidation never runs and samples survive a correction-profile change
  // (bench: oled_generic->lcd_wled with No Correction->Auto kept both
  // samples and their 0.0828 floor). The fingerprint's tech+ccss tokens
  // catch the reset at record time even with no event; the handler call
  // (structural pin below) wipes eagerly on the user gesture.
  globalThis.__noiseMode = { value: 'measured' };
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
  assert(S.meterStepNoiseSigma('10%') === null,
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
  globalThis.__noiseMode = null;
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
  globalThis.__noiseMode = { value: 'measured' };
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

// ---------------------------------------------------------------------------
// Report — machine-readable single JSON line; t/rgb_balance_formula.t
// (prove harness) decodes it into TAP assertions. Keep stdout JSON-only.
// ---------------------------------------------------------------------------
console.log(JSON.stringify({ passed: passed, failed: failed, results: results }));
process.exit(failed ? 1 : 0);
