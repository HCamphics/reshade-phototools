"""Regression test for perf.py's baseline gate.

The gate once compared every measurement against itself: `new_baseline = dict(baseline)` is a shallow copy, so
recording the run's medians overwrote the per-effect dict the comparison read one line later. Delta was always 1.0,
`--check-baseline` exited 0 at a +85% regression, and nothing said so. These cases pin the behaviour that fix has to
keep: it fires on a real delta, it says why when it compares nothing, and it stays quiet when the frame times are fine.

Run: python3 _dev/tools/tests/test_perf_baseline.py
"""
import importlib.util
import io
import json
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path

PERF = Path(__file__).resolve().parents[1] / 'perf.py'

spec = importlib.util.spec_from_file_location('perf_under_test', PERF)
perf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(perf)

tmp = Path(tempfile.mkdtemp())
(tmp / 'perf_cases.json').write_text(json.dumps({'HC_LensFilters': {'scatter': {'technique': 'T', 'passes': []}}}))

# Wine and the measurement layer are stubbed: what is under test is the comparison, not the runner.
perf.BENCH = tmp
perf.find_wine = lambda: 'wine'
perf.setup_prefix = lambda wine: tmp
perf.print_table = lambda *a, **k: None
perf.print_aco_stats = lambda text: None
perf.run_case = lambda *a, **k: (
    [('Scatter0', {'min': 0.6, 'median': 0.68, 'p95': 0.7}),
     ('Scatter1', {'min': 0.2, 'median': 0.24, 'p95': 0.3})],
    1.0, '', {}, [])

fails = []
checks = []


def run(baseline, argv=('HC_LensFilters', '--check-baseline', '--no-lab')):
    if baseline is None:
        (tmp / 'baseline.json').unlink(missing_ok=True)
    else:
        (tmp / 'baseline.json').write_text(json.dumps(baseline))
    out = io.StringIO()
    with redirect_stdout(out):
        code = perf.main(list(argv))
    return code, out.getvalue()


def check(what, ok, detail=''):
    checks.append(what)
    print(('  ok   ' if ok else '  FAIL ') + what + ('' if ok else '  <- ' + str(detail)))
    if not ok:
        fails.append(what)


# 1. A real delta fires, and both passes are named.
code, text = run({'HC_LensFilters': {'scatter': {'Scatter0': 0.60, 'Scatter1': 0.20}}})
check('a +13% and a +20% are both reported', code == 1 and 'Scatter0: 0.600 -> 0.680' in text
      and 'Scatter1: 0.200 -> 0.240' in text, text)

# 2. A baseline under another effect is a diagnosis, not a pass.
code, text = run({'HC_DigitalSensor': {'scatter': {'Scatter0': 0.60}}})
check('a baseline for the wrong effect is reported', code == 1 and "no baseline row for effect" in text, text)

# 3. No baseline at all must not read as "no regression".
code, text = run(None)
check('a missing baseline is reported', code == 1 and 'no baseline at' in text, text)

# 4. A pass that has no baseline row is skipped out loud, and the rest still compare.
code, text = run({'HC_LensFilters': {'scatter': {'Scatter0': 0.60, 'Scatter1': 0.20, 'Gone': 1.0}}})
check('the passes that do have rows still compare', '2 pass(es) compared' in text, text)

# 5. A run that is not slower stays quiet - the gate must not become a permanent failure.
code, text = run({'HC_LensFilters': {'scatter': {'Scatter0': 0.80, 'Scatter1': 0.30}}})
check('a faster-than-baseline run passes', code == 0 and '2 pass(es) compared' in text, text)

# 6. Save then check round-trips, which is how a baseline is normally created.
out = io.StringIO()
with redirect_stdout(out):
    perf.main(['HC_LensFilters', '--save-baseline'])
saved = json.loads((tmp / 'baseline.json').read_text())
code, text = run(saved)
check('save then check round-trips', code == 0 and '2 pass(es) compared' in text, text)
check('the saved baseline holds median ms per pass',
      saved.get('HC_LensFilters', {}).get('scatter', {}).get('Scatter0') == 0.68, saved)

print('\n%d checks passed' % len(checks) if not fails else '\n%d of %d FAILED' % (len(fails), len(checks)))
sys.exit(1 if fails else 0)
