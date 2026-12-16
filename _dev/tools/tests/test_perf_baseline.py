"""Regression tests for perf.py's baseline gate and perf.json v1/v2 parsing.

The gate once compared every measurement against itself: `new_baseline = dict(baseline)` is a shallow copy, so
recording the run's medians overwrote the per-effect dict the comparison read one line later. Delta was always 1.0,
`--check-baseline` exited 0 at a +85% regression, and nothing said so. These cases pin the behaviour that fix has to
keep, plus the v2 result / baseline migration:
  * v1 baselines are flat row maps, including old split-pass rows like `HC_DigitalSensor__0_SensorNoise`, whose
    numeric medians are summed to sanity-check a v2 technique total; the measured effect's own total must be compared.
  * v2 baselines are per-case `{"schema": 2, "rows": {...}}` entries, so migrating one case never reclassifies the
    untouched v1 entries in a shared baseline file.
  * duplicate technique names from two effects are deterministically suffixed.
  * incomplete/partial v2 recording windows are rejected before they can be gated.
  * TOTAL sums technique-total rows only (no per-pass double count); per-pass rows are still shown and gated.

Run: python3 _dev/tools/tests/test_perf_baseline.py
"""
import importlib.util
import io
import json
import re
import sys
import tempfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

PERF = Path(__file__).resolve().parents[1] / 'perf.py'

spec = importlib.util.spec_from_file_location('perf_under_test', PERF)
perf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(perf)

tmp = Path(tempfile.mkdtemp())
(tmp / 'perf_cases.json').write_text(json.dumps({
    'HC_LensFilters': {'scatter': {'techniques': ['HC_Motion@HC_Motion.fx']}},
    'HC_DigitalSensor': {'scatter': {'techniques': ['HC_DigitalSensor@HC_DigitalSensor.fx']}},
}))

# Wine and the measurement layer are stubbed: what is under test is parsing and the comparison, not the runner.
perf.BENCH = tmp
perf.find_wine = lambda: 'wine'
perf.setup_prefix = lambda wine: tmp
perf.print_aco_stats = lambda text: None

fails = []
checks = []
DEFAULT_ARGS = ('HC_LensFilters', '--check-baseline', '--no-lab')


def check(what, ok, detail=''):
    checks.append(what)
    print(('  ok   ' if ok else '  FAIL ') + what + ('' if ok else '  <- ' + str(detail)))
    if not ok:
        fails.append(what)


def close(a, b, tol=1e-9):
    return abs(a - b) <= tol


V1_ROWS = [
    ('Scatter0', {'min': 0.6, 'median': 0.68, 'p95': 0.7}),
    ('Scatter1', {'min': 0.2, 'median': 0.24, 'p95': 0.3}),
]


def v1_run_case(*a, **k):
    return V1_ROWS, 1.0, '', (2, 2), [], 1, {'Scatter0': 'v1', 'Scatter1': 'v1'}


def v2_run_from(result):
    def run_case(*a, **k):
        parsed = perf.parse_perf_result(result)
        return (parsed.rows, 1.0, '', parsed.counts, parsed.drift, parsed.schema, parsed.kinds)
    return run_case


def run(baseline, argv=DEFAULT_ARGS, result_fn=v1_run_case):
    if baseline is None:
        (tmp / 'baseline.json').unlink(missing_ok=True)
    else:
        (tmp / 'baseline.json').write_text(json.dumps(baseline))
    perf.run_case = result_fn
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = perf.main(list(argv))
    return code, out.getvalue(), err.getvalue()


V2_RESULT = {
    'schema': 2,
    'warmup_frames': 10,
    'target_frames': 4,
    'recorded_frames': 4,
    'origin_start': 100,
    'origin_end': 103,
    'techniques': [
        {
            'name': 'HC_Motion',
            'pass_names': ['MotionPrep', 'Scatter'],
            'origin_frames': [100, 101, 102, 103],
            'total_ms': [0.64, 0.66, 0.70, 0.72],
            'passes_ms': [
                [0.10, 0.11, 0.12, 0.13],
                [0.20, 0.22, 0.24, 0.26],
            ],
        },
        {
            'name': 'HC_CameraLink',
            'pass_names': ['Link'],
            'origin_frames': [100, 101, 102, 103],
            'total_ms': [0.30, 0.31, 0.32, 0.33],
            'passes_ms': [[0.30, 0.31, 0.32, 0.33]],
        },
    ],
}

V2_DIGITAL = {
    'schema': 2,
    'warmup_frames': 10,
    'target_frames': 4,
    'recorded_frames': 4,
    'origin_start': 100,
    'origin_end': 103,
    'techniques': [
        {
            'name': 'HC_DigitalSensor',
            'pass_names': ['SensorNoise'],
            'origin_frames': [100, 101, 102, 103],
            'total_ms': [5.90, 5.95, 6.00, 6.05],
            'passes_ms': [[5.90, 5.95, 6.00, 6.05]],
        },
        {
            'name': 'HC_CameraLink',
            'pass_names': ['Link'],
            'origin_frames': [100, 101, 102, 103],
            'total_ms': [0.29, 0.30, 0.30, 0.31],
            'passes_ms': [[0.29, 0.30, 0.30, 0.31]],
        },
    ],
}


# 1. v2 parsing: row order, naming, stats, drift, duplicates and coverage metadata.
parsed = perf.parse_perf_result(V2_RESULT)
expected_names = [
    'HC_Motion',
    'HC_Motion / MotionPrep',
    'HC_Motion / Scatter',
    'HC_CameraLink',
    'HC_CameraLink / Link',
]
check('v2 rows are technique totals then passes in JSON order',
      [name for name, _ in parsed.rows] == expected_names, [name for name, _ in parsed.rows])
check('v2 row kinds distinguish totals and passes',
      [parsed.kinds[name] for name, _ in parsed.rows] == ['total', 'pass', 'pass', 'total', 'pass'], parsed.kinds)
motion = parsed.rows[0][1]
check('v2 total_ms is per-sample and passes_ms rows are per-pass (passes_ms[pass][sample])',
      close(motion['min'], 0.64) and close(motion['median'], 0.70) and close(motion['p95'], 0.72)
      and close(parsed.rows[1][1]['median'], 0.12) and close(parsed.rows[2][1]['median'], 0.24),
      parsed.rows[:3])
drift = dict(parsed.drift)
check('v2 drift compares first and second half medians',
      close(drift['HC_Motion'], (0.72 - 0.66) / 0.66 * 100.0, 1e-6)
      and close(drift['HC_Motion / MotionPrep'], (0.13 - 0.11) / 0.11 * 100.0, 1e-6), drift)

fallback = {
    'schema': 2,
    'techniques': [
        {'name': 'HC_Motion', 'pass_names': ['', 'MotionPrep'],
         'total_ms': [1.0], 'passes_ms': [[0.1], [0.2]]},
        {'name': 'HC_Shutter', 'pass_names': ['MotionPrep', None],
         'total_ms': [1.0], 'passes_ms': [[0.3], [0.4]]},
    ],
}
fallback_names = [name for name, _ in perf.parse_perf_result(fallback).rows]
check('unnamed passes fall back to pass_<index>',
      'HC_Motion / pass_0' in fallback_names and 'HC_Shutter / pass_1' in fallback_names, fallback_names)
check('the same pass name in two techniques does not collide',
      fallback_names.count('HC_Motion / MotionPrep') == 1
      and fallback_names.count('HC_Shutter / MotionPrep') == 1, fallback_names)

duplicate = {
    'schema': 2,
    'techniques': [{'name': 'T', 'pass_names': ['Same', 'Same'],
                    'total_ms': [1.0], 'passes_ms': [[0.1], [0.2]]}],
}
check('duplicate pass names inside a technique are made unique',
      [name for name, _ in perf.parse_perf_result(duplicate).rows] == ['T', 'T / Same', 'T / Same #2'],
      [name for name, _ in perf.parse_perf_result(duplicate).rows])

duplicate_techs = {
    'schema': 2,
    'techniques': [
        {'name': 'HC_Motion', 'pass_names': ['MotionPrep'],
         'total_ms': [1.0], 'passes_ms': [[0.4]]},
        {'name': 'HC_Motion', 'pass_names': ['MotionPrep'],
         'total_ms': [2.0], 'passes_ms': [[0.9]]},
        {'name': 'HC_Motion', 'pass_names': ['MotionPrep'],
         'total_ms': [3.0], 'passes_ms': [[1.4]]},
    ],
}
dup_parsed = perf.parse_perf_result(duplicate_techs)
check('duplicate technique names are deterministically disambiguated with their pass rows',
      [name for name, _ in dup_parsed.rows] == [
          'HC_Motion', 'HC_Motion / MotionPrep',
          'HC_Motion #2', 'HC_Motion #2 / MotionPrep',
          'HC_Motion #3', 'HC_Motion #3 / MotionPrep',
      ]
      and [dup_parsed.kinds[name] for name, _ in dup_parsed.rows] ==
      ['total', 'pass', 'total', 'pass', 'total', 'pass']
      and all(close(dup_parsed.rows[i][1]['median'], v)
              for i, v in enumerate((1.0, 0.4, 2.0, 0.9, 3.0, 1.4))),
      [name for name, _ in dup_parsed.rows])


def expected_error(payload, labels):
    try:
        perf.parse_perf_result(payload, labels)
    except perf.PerfResultError as exc:
        return str(exc)
    return None


link_only = {
    'schema': 2,
    'techniques': [
        {'name': 'HC_CameraLink', 'pass_names': ['Publish'],
         'total_ms': [1.0], 'passes_ms': [[1.0]]},
    ],
}
check('expected technique check catches a link-only v2 result',
      'did not emit: HC_Motion' in (expected_error(link_only, ['HC_CameraLink', 'HC_Motion']) or ''),
      expected_error(link_only, ['HC_CameraLink', 'HC_Motion']))
check('expected technique check accepts all requested techniques',
      expected_error(link_only, ['HC_CameraLink']) is None)
multi_missing = {
    'schema': 2,
    'techniques': [
        {'name': 'HC_CameraLink', 'pass_names': ['Publish'], 'total_ms': [1.0], 'passes_ms': [[1.0]]},
        {'name': 'HC_Shutter', 'pass_names': ['Flicker'], 'total_ms': [2.0], 'passes_ms': [[2.0]]},
    ],
}
check('expected technique check catches a missing secondary technique',
      'did not emit: HC_Motion' in (expected_error(multi_missing, ['HC_CameraLink', 'HC_Motion', 'HC_Shutter']) or ''),
      expected_error(multi_missing, ['HC_CameraLink', 'HC_Motion', 'HC_Shutter']))


def parse_error(payload):
    try:
        perf.parse_perf_result(payload)
    except perf.PerfResultError as exc:
        return str(exc)
    return None


err_text = parse_error({**V2_RESULT, 'recorded_frames': 2})
check('incomplete recorded_frames reports clearly',
      err_text is not None and 'incomplete' in err_text and 'recorded_frames' in err_text
      and 'target_frames' in err_text, err_text)
err_text = parse_error({**V2_RESULT, 'target_frames': 5, 'recorded_frames': 5})
check('per-technique samples below target_frames reports clearly',
      err_text is not None and 'incomplete' in err_text and 'target_frames' in err_text
      and 'HC_Motion' in err_text, err_text)

single_sample_partial = {
    'schema': 2,
    'warmup_frames': 10,
    'target_frames': 100,
    'recorded_frames': 1,
    'origin_start': 5,
    'origin_end': 5,
    'techniques': [{
        'name': 'HC_Motion', 'pass_names': ['MotionPrep'],
        'origin_frames': [5], 'total_ms': [0.5], 'passes_ms': [[0.4]],
    }],
}
err_text = parse_error(single_sample_partial)
check('single-sample/partial v2 window is rejected before gating',
      err_text is not None and 'incomplete' in err_text and 'recorded_frames 1' in err_text, err_text)

err_text = parse_error({**V2_RESULT, 'origin_start': 99})
check('origin_start mismatch against origin_frames union reports clearly',
      err_text is not None and 'origin_start' in err_text and 'origin_frames' in err_text, err_text)
err_text = parse_error({**V2_RESULT, 'origin_end': 104})
check('origin_end mismatch against origin_frames union reports clearly',
      err_text is not None and 'origin_end' in err_text and 'origin_frames' in err_text, err_text)
err_text = parse_error({**V2_RESULT, 'warmup_frames': '10'})
check('invalid metadata field reports clearly',
      err_text is not None and 'warmup_frames' in err_text, err_text)

union_mismatch = {
    'schema': 2,
    'target_frames': 2,
    'recorded_frames': 2,
    'origin_start': 1,
    'origin_end': 3,
    'techniques': [
        {'name': 'A', 'pass_names': [], 'origin_frames': [1, 2],
         'total_ms': [1.0, 1.0], 'passes_ms': []},
        {'name': 'B', 'pass_names': [], 'origin_frames': [2, 3],
         'total_ms': [1.0, 1.0], 'passes_ms': []},
    ],
}
err_text = parse_error(union_mismatch)
check('recorded_frames must match the distinct origin_frames union',
      err_text is not None and 'recorded_frames' in err_text and 'origin_frames' in err_text, err_text)

TOTAL_RE = re.compile(r'^TOTAL\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s*$', re.M)


def total_of(text):
    m = TOTAL_RE.search(text)
    return tuple(float(v) for v in m.groups()) if m else None


out = io.StringIO()
with redirect_stdout(out):
    perf.print_table('scatter', (1920, 1080), parsed.rows, 1.0, parsed.counts, parsed.drift, parsed.kinds)
v2_table = out.getvalue()
v2_total = total_of(v2_table)
check('v2 TOTAL sums technique totals only, not pass rows',
      v2_total is not None and all(close(a, b, 0.0005) for a, b in zip(v2_total, (0.94, 1.02, 1.05))),
      (v2_total, v2_table))
check('v2 table still shows the per-pass rows',
      'HC_Motion / MotionPrep' in v2_table and 'HC_Motion / Scatter' in v2_table, v2_table)

out = io.StringIO()
with redirect_stdout(out):
    perf.print_table('scatter', (1920, 1080), V1_ROWS, 1.0, (2, 2), [], None)
v1_total = total_of(out.getvalue())
check('v1 TOTAL still sums every row',
      v1_total is not None and all(close(a, b, 0.0005) for a, b in zip(v1_total, (0.80, 0.92, 1.00))),
      (v1_total, out.getvalue()))


# 2. v1 result + v1 baseline: the existing gate behaviour is unchanged.
code, text, err = run({'HC_LensFilters': {'scatter': {'Scatter0': 0.60, 'Scatter1': 0.20}}})
check('v1: a +13% and a +20% are both reported',
      code == 1 and 'Scatter0: 0.600 -> 0.680' in text and 'Scatter1: 0.200 -> 0.240' in text
      and '2 pass(es) compared' in text, text + err)

code, text, err = run({'HC_DigitalSensor': {'scatter': {'Scatter0': 0.60}}})
check('v1: a baseline for the wrong effect is reported',
      code == 1 and 'no baseline row for effect' in text, text + err)

code, text, err = run(None)
check('v1: a missing baseline is reported', code == 1 and 'no baseline at' in text, text + err)

code, text, err = run({'HC_LensFilters': {'scatter': {'Scatter0': 0.80, 'Gone': 1.0}}})
check('v1: a pass with no baseline row is skipped out loud and the rest compare',
      code == 0 and '1 pass(es) compared' in text
      and 'Scatter1: no baseline row for this pass' in text, text + err)

code, text, err = run({'HC_LensFilters': {'scatter': {'Scatter0': 0.80, 'Scatter1': 0.30}}})
check('v1: a faster-than-baseline run passes',
      code == 0 and '2 pass(es) compared' in text, text + err)

code, text, err = run(None, argv=('HC_LensFilters', '--save-baseline', '--no-lab'))
saved_v1 = json.loads((tmp / 'baseline.json').read_text())
code2, text2, err2 = run(saved_v1)
check('v1: save then check round-trips',
      code == 0 and code2 == 0 and '2 pass(es) compared' in text2, text2 + err2)
check('v1: the saved baseline holds median ms per pass',
      saved_v1.get('HC_LensFilters', {}).get('scatter', {}).get('Scatter0') == 0.68
      and 'schema' not in saved_v1, saved_v1)


# 3. v2 result + v1 baseline: real split-pass rows synthesize the technique total,
#    passes are skipped, and the measured effect's own total must be compared.
split_pass_baseline = {'HC_DigitalSensor': {'scatter': {
    'HC_CameraLink': 0.30,
    'HC_DigitalSensor__0_SensorNoise': 3.5,
    'HC_DigitalSensor__1_Clamp': 2.5,
}}}
code, text, err = run(split_pass_baseline, argv=('HC_DigitalSensor', '--check-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_DIGITAL))
out_text = text + err
check('v2 + v1 split baseline: synthesized totals compare and pass rows skip',
      code == 0 and '2 row(s) compared' in out_text
      and 'HC_DigitalSensor / SensorNoise: skipped - pass rows are not compared against a v1 baseline' in out_text
      and 'HC_CameraLink / Link: skipped - pass rows are not compared against a v1 baseline' in out_text
      and 'HC_DigitalSensor: no technique-total row' not in out_text
      and 'REGRESSIONS' not in out_text, out_text)

split_5ms_baseline = {'HC_DigitalSensor': {'scatter': {
    'HC_CameraLink': 0.30,
    'HC_DigitalSensor__0_SensorNoise': 3.0,
    'HC_DigitalSensor__1_Clamp': 2.0,
}}}
code, text, err = run(split_5ms_baseline, argv=('HC_DigitalSensor', '--check-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_DIGITAL))
check('v2 + v1 split baseline: a 5.0 ms synthetic total catches the 6.0 ms regression',
      code == 1 and '2 row(s) compared' in text
      and 'scatter/HC_DigitalSensor: 5.000 -> 6.000 ms (20%)' in text
      and 'REGRESSIONS' in text, text + err)

link_only_baseline = {'HC_DigitalSensor': {'scatter': {'HC_CameraLink': 0.30}}}
code, text, err = run(link_only_baseline, argv=('HC_DigitalSensor', '--check-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_DIGITAL))
check('v2 + v1 baseline: a link-only match cannot satisfy the effect-total sanity check',
      code == 1 and '1 row(s) compared' in text
      and 'did not compare the measured effect total' in text and "'HC_DigitalSensor'" in text,
      text + err)

no_match_baseline = {'HC_DigitalSensor': {'scatter': {'NotATechnique': 1.0}}}
code, text, err = run(no_match_baseline, argv=('HC_DigitalSensor', '--check-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_DIGITAL))
check('v2 + v1 baseline: fails when nothing matches, not a silent pass',
      code == 1 and '0 row(s) compared' in text and 'nothing was compared' in text, text + err)

# 4. v2 result + v2 per-case baseline: both totals and pass rows gate at 8%.
def v2_case_baseline(effect, case, rows):
    return {effect: {case: {'schema': 2, 'rows': rows}}}


V2_OK_ROWS = {
    'HC_Motion': 0.68,
    'HC_Motion / MotionPrep': 0.12,
    'HC_Motion / Scatter': 0.25,
    'HC_CameraLink': 0.30,
    'HC_CameraLink / Link': 0.31,
}
code, text, err = run(v2_case_baseline('HC_LensFilters', 'scatter', V2_OK_ROWS),
                      result_fn=v2_run_from(V2_RESULT))
check('v2 + v2 baseline: both totals and passes compare',
      code == 0 and '5 row(s) compared' in text and 'REGRESSIONS' not in text, text + err)

pass_regression_rows = {**V2_OK_ROWS, 'HC_Motion / MotionPrep': 0.10}
code, text, err = run(v2_case_baseline('HC_LensFilters', 'scatter', pass_regression_rows),
                      result_fn=v2_run_from(V2_RESULT))
check('v2 + v2 baseline: a pass-only regression fires at 8%',
      code == 1 and 'scatter/HC_Motion / MotionPrep: 0.100 -> 0.120 ms (20%)' in text
      and 'REGRESSIONS' in text and 'scatter/HC_Motion: 0.680' not in text, text + err)

total_regression_rows = {**V2_OK_ROWS, 'HC_Motion': 0.60}
code, text, err = run(v2_case_baseline('HC_LensFilters', 'scatter', total_regression_rows),
                      result_fn=v2_run_from(V2_RESULT))
check('v2 + v2 baseline: a technique-total regression fires at 8%',
      code == 1 and 'scatter/HC_Motion: 0.600 -> 0.700 ms (17%)' in text
      and 'REGRESSIONS' in text, text + err)

# 5. Save-baseline in v2 writes a per-case schema marker and every row, then round-trips.
existing_v1 = {'schema': 2, 'HC_DigitalSensor': {'other': {'HC_Motion': 0.90}}}
code, text, err = run(existing_v1, argv=('HC_LensFilters', '--save-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_RESULT))
saved_v2 = json.loads((tmp / 'baseline.json').read_text())
case_saved = saved_v2.get('HC_LensFilters', {}).get('scatter', {})
rows_saved = case_saved.get('rows', {})
expected_saved = {
    'HC_Motion': 0.70,
    'HC_Motion / MotionPrep': 0.12,
    'HC_Motion / Scatter': 0.24,
    'HC_CameraLink': 0.32,
    'HC_CameraLink / Link': 0.32,
}
check('v2 save-baseline writes a per-case schema 2 entry with total and pass rows',
      code == 0 and 'schema' not in saved_v2 and case_saved.get('schema') == 2
      and set(rows_saved) == set(expected_saved)
      and all(close(rows_saved[k], v) for k, v in expected_saved.items()), (code, saved_v2, text + err))
check('v2 save-baseline preserves other effect keys and removes top-level schema',
      saved_v2.get('HC_DigitalSensor') == existing_v1['HC_DigitalSensor']
      and 'schema' not in saved_v2, saved_v2)

code, text, err = run(saved_v2, result_fn=v2_run_from(V2_RESULT))
check('v2 save then check round-trips',
      code == 0 and '5 row(s) compared' in text and 'REGRESSIONS' not in text, text + err)

# Per-case migration isolation: saving one effect into a shared v1 baseline must leave the other effect plain.
shared_v1 = {
    'schema': 2,
    'HC_DigitalSensor': {'scatter': {
        'HC_CameraLink': 0.30,
        'HC_DigitalSensor__0_SensorNoise': 3.5,
        'HC_DigitalSensor__1_Clamp': 2.5,
    }},
    'HC_LensFilters': {'scatter': {'HC_Motion': 0.66, 'HC_Motion / MotionPrep': 0.10}},
}
code, text, err = run(shared_v1, argv=('HC_LensFilters', '--save-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_RESULT))
shared_saved = json.loads((tmp / 'baseline.json').read_text())
check('per-case migration leaves untouched v1 entries plain',
      code == 0 and 'schema' not in shared_saved
      and shared_saved['HC_LensFilters']['scatter']['schema'] == 2
      and shared_saved['HC_DigitalSensor'] == shared_v1['HC_DigitalSensor'], shared_saved)

code, text, err = run(shared_saved, argv=('HC_DigitalSensor', '--check-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_DIGITAL))
out_text = text + err
check('untouched v1 entry still uses v1 sanity (synthesized total, skipped passes)',
      code == 0 and '2 row(s) compared' in out_text
      and 'HC_DigitalSensor / SensorNoise: skipped - pass rows are not compared against a v1 baseline' in out_text
      and 'HC_CameraLink / Link: skipped - pass rows are not compared against a v1 baseline' in out_text
      and 'REGRESSIONS' not in out_text, out_text)

legacy_top_level = {'schema': 2, 'HC_DigitalSensor': {'scatter': {
    'HC_CameraLink': 0.30,
    'HC_DigitalSensor__0_SensorNoise': 3.5,
    'HC_DigitalSensor__1_Clamp': 2.5,
}}}
code, text, err = run(legacy_top_level, argv=('HC_DigitalSensor', '--check-baseline', '--no-lab'),
                      result_fn=v2_run_from(V2_DIGITAL))
check('a legacy top-level schema marker is ignored for per-case detection',
      code == 0 and '2 row(s) compared' in text
      and 'skipped - pass rows are not compared against a v1 baseline' in text, text + err)


# 6. Malformed / empty results and bad coverage report clearly instead of crashing or passing.
err_text = parse_error({})
check('v1 without passes_ms reports clearly', err_text is not None and 'passes_ms' in err_text, err_text)
err_text = parse_error({'passes_ms': []})
check('v1 with no frames reports clearly', err_text is not None and 'no frames' in err_text, err_text)
err_text = parse_error({'schema': 2, 'techniques': []})
check('v2 with no techniques reports clearly', err_text is not None and 'no techniques' in err_text, err_text)
err_text = parse_error({'schema': 2, 'techniques': [{'name': 'T', 'pass_names': ['P'],
                                                     'passes_ms': [[1.0]]}]})
check('v2 without total_ms reports clearly', err_text is not None and 'total_ms' in err_text, err_text)
err_text = parse_error({'schema': 2, 'techniques': [{'name': 'T', 'pass_names': ['P'],
                                                     'total_ms': [1.0, 2.0], 'passes_ms': [[1.0]]}]})
check('v2 with unaligned pass samples reports clearly', err_text is not None and 'align' in err_text, err_text)
err_text = parse_error({'schema': 2, 'techniques': [{'name': 'T', 'pass_names': [],
                                                     'total_ms': [], 'passes_ms': []}]})
check('v2 with empty total samples reports clearly', err_text is not None and 'no samples' in err_text, err_text)
err_text = parse_error([])
check('non-object perf.json reports clearly', err_text is not None and 'expected an object' in err_text, err_text)


def malformed_run_case(*a, **k):
    parsed_bad = perf.parse_perf_result({'schema': 2, 'techniques': []})
    return parsed_bad.rows, 0.0, '', parsed_bad.counts, parsed_bad.drift, parsed_bad.schema, parsed_bad.kinds


code, text, err = run(None, result_fn=malformed_run_case)
check('malformed/empty perf.json reports clearly and exits 1',
      code == 1 and 'ERROR' in err and 'contains no techniques' in err, (code, text, err))


def partial_run_case(*a, **k):
    parsed_partial = perf.parse_perf_result(single_sample_partial)
    return parsed_partial.rows, 0.0, '', parsed_partial.counts, parsed_partial.drift, parsed_partial.schema, parsed_partial.kinds


code, text, err = run(None, result_fn=partial_run_case)
check('partial v2 window errors through main instead of gating',
      code == 1 and 'ERROR' in err and 'incomplete' in err and 'recorded_frames 1' in err,
      (code, text, err))

print('\n%d checks passed' % len(checks) if not fails else '\n%d of %d FAILED' % (len(fails), len(checks)))
sys.exit(1 if fails else 0)
