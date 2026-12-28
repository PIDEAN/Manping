"""Exercise the bundled shader presets on a static local source, including real frame checks."""
import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
PRESETS = (
    ['None']
    + [f'Anime4K/{level}{v}' for level in ['Low', 'High'] for v in ['A', 'B', 'C', 'AA', 'BB', 'CA']]
    + ['ArtCNN/' + v for v in ['C4F16', 'C4F16_DN', 'C4F16_DS', 'C4F32', 'C4F32_DN', 'C4F32_DS',
                               'C4F32Ani4KI2', 'C4F32AniSDI4']]
    + ['Ravu/' + v for v in ['lite-ar-r2', 'lite-ar-r3', 'lite-ar-r4', 'lite-r2', 'lite-r3', 'lite-r4']]
    + ['nnedi3/' + v for v in ['Basic', 'Plus', 'Pro', 'ProMax']]
)


def render_fields(data):
    return dict(item.split('=', 1) for item in data.get('render', '').split() if '=' in item)


def render_failures(data, preset, baseline, isolated):
    failures = []
    stats = render_fields(data)
    if not data.get('renderReady') or data.get('time', 0) <= 0 or int(stats.get('frames', 0)) <= 0:
        failures.append('no playback')
    if int(stats.get('linkFailures', -1)) != 0:
        failures.append('shader link')
    if data.get('shaderRequested') != (preset != 'None'):
        failures.append('wrong preset state')
    if isolated:
        times = [sample['mediaSecond'] for sample in data.get('metricSamples', []) if 'mediaSecond' in sample]
        if len(times) < 2 or times[-1] <= times[0]:
            failures.append('media clock')
        if data.get('viewportPixels') != [1280, 720] or stats.get('size') != '1280x720':
            failures.append('viewport')
        frame = int(stats.get('sampleFrame', 0))
        peak = float(stats.get('sampledPeak', 0))
        if (not 30 <= frame <= int(stats.get('frames', 0)) or not math.isfinite(peak) or peak <= 0
                or not stats.get('sampleHash', '').strip('0') or int(stats.get('shaderLinks', 0)) <= 0):
            failures.append('missing frame evidence')
        if preset != 'None':
            if int(stats.get('shaderLinks', 0)) <= int(baseline.get('shaderLinks', 0)):
                failures.append('no extra shader links')
            if not baseline.get('sampleHash') or stats.get('sampleHash') == baseline['sampleHash']:
                failures.append('no difference from reference')
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, default=ROOT / '.build/debug/Manping')
    parser.add_argument('--media', type=Path, default=Path('/tmp/manping-static.mp4'))
    parser.add_argument('--out', type=Path)
    parser.add_argument('--evidence', type=Path)
    parser.add_argument('--preset', action='append', choices=PRESETS[1:],
                        help='Run this preset and the unfiltered reference. Repeat to choose several.')
    parser.add_argument('--seconds', type=int, help='Observation time per preset, below the 90 s process deadline')
    parser.add_argument('--linear', action='store_true', help='Use production EDR target instead of forcing SDR')
    parser.add_argument('--isolated', action='store_true', help='Quiet fixture with a fixed 1280x720 pixel viewport')
    args = parser.parse_args()
    if args.seconds is not None and not 0 < args.seconds < 90:
        parser.error('observation time must be positive and below the process deadline')
    binary = args.app / 'Contents/MacOS/Manping' if args.app.is_dir() else args.app
    media = args.media.resolve()
    if not media.is_file() or not binary.is_file():
        parser.error('a local static video and app executable are required')
    out = args.out or (ROOT / '.build/shader-matrix' if args.isolated else Path('/tmp/manping-shader-matrix'))
    evidence = args.evidence or (out / 'summary.json' if args.isolated else ROOT / 'docs/evidence/shader-runtime-matrix.json')
    out.mkdir(parents=True, exist_ok=True)
    evidence.parent.mkdir(parents=True, exist_ok=True)
    results = []
    baseline = {}
    env = dict(os.environ, PATH='/usr/bin:/bin:/usr/sbin:/sbin', MANPING_RENDER_DIAGNOSTICS='1')
    for preset in PRESETS:
        if args.preset and preset != 'None' and preset not in args.preset:
            continue
        name = preset.replace('/', '-')
        seconds = args.seconds or (12 if preset.startswith('nnedi3') else 6)
        # Each child gets a fresh report path. A previous successful run cannot mask a failure.
        with tempfile.TemporaryDirectory(dir=out) as temp:
            path = Path(temp) / (name + '.json')
            cmd = [str(binary.resolve()), '--diagnose', str(media), '--seconds', str(seconds),
                   '--report', str(path.resolve())]
            if args.isolated:
                cmd += ['--perf-fixture', '--perf-play-local', str(media), '--skip-auth', '--fixed-viewport']
            if not args.linear:
                cmd.append('--sdr')
            if preset != 'None':
                cmd += ['--preset', preset]
            start = time.monotonic()
            log_path = out / (name + '.log')
            with log_path.open('w') as log:
                try:
                    status = subprocess.run(cmd, stdout=log, stderr=log, timeout=90, env=env).returncode
                except subprocess.TimeoutExpired:
                    status = 'timeout'
            row = dict(preset=preset, seconds=seconds, exit=status, elapsed=round(time.monotonic() - start, 2))
            if path.is_file():
                data = json.loads(path.read_text())
                path.replace(out / path.name)
                row.update({key: data.get(key) for key in ['render', 'error', 'hwdec', 'time', 'metrics', 'shaderRequested']})
                row['shaderErrors'] = [line for line in data.get('shaderEvents', [])
                                       if any(key in line.lower() for key in ('error', 'failed', 'status=0'))]
                failures = render_failures(data, preset, baseline, args.isolated)
                if args.isolated and 'PERF media_isolation requested=1 verified=1' not in log_path.read_text(errors='replace'):
                    failures.append('media isolation unverified')
                if failures:
                    row['failures'] = failures
                elif preset == 'None' and not status and not row['error'] and not row['shaderErrors']:
                    baseline = render_fields(data)
            else:
                row['missingReport'] = True
            results.append(row)
            print(json.dumps(row), flush=True)
            evidence.write_text(json.dumps(results, indent=2) + '\n')
    return int(any(any(row.get(key) for key in ('exit', 'missingReport', 'failures', 'error', 'shaderErrors'))
                   for row in results))


if __name__ == '__main__':
    raise SystemExit(main())
