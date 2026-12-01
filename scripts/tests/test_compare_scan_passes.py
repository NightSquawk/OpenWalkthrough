"""Run with python -m unittest discover -s scripts/tests from the repository root."""

import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from uuid import uuid4

import numpy as np


SCRIPT = Path(__file__).resolve().parents[1] / 'compare-scan-passes.py'
TIMES = [0.0, 0.7, 1.4, 8.0, 37.0, 37.7, 38.4]


def yaw(degrees):
    c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
    return np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]])


def archive(part, slip=0.0, change_origin=False, departure=True, angle=13, foreground=False):
    """Ray-cast one fixed wall. Only the *saved* pose gets the injected return offset."""
    raw = part / 'raw'
    raw.mkdir(parents=True)
    scan_id = str(uuid4()).upper()
    frame = yaw(112) if change_origin else np.eye(3)
    offset = np.array([120., -14., 90.]) if change_origin else np.zeros(3)
    wall = np.array([[-4., 0., -2.], [4., 0., -2.]]) @ frame.T + offset
    feature = dict(kind='wall', outline=wall[:, [0, 2]].tolist(), bottomY=-3+offset[1], topY=3+offset[1])
    (part / 'Scan.json').write_text(json.dumps(dict(id=scan_id, floorPlan={'features': [feature]})))
    clock = 100.0 if change_origin else 70000.0
    rows = [dict(kind='header', elapsedSeconds=0., payload={'runID': scan_id}),
            dict(kind='lifecycle', elapsedSeconds=0.5, payload={'event': 'scanning'})]
    for i, t in enumerate(TIMES):
        later = i >= 4
        w, h = 80, 60
        # Variable calibration, oblique viewing angles, lateral and axial phone travel.
        fx, fy, cx, cy = (88., 77., 33., 31.) if later else (72., 85., 47., 25.)
        turn = 100 if i == 3 and departure else (angle if later else -6) + i % 3
        rot = yaw(turn)
        true_origin = np.array([0.02 * (i % 3) + (0.35 if later else 0), 0.04*(i % 3), 0.18 if later else 0.])
        v, u = np.indices((h, w))
        ray = np.stack([(u-cx)/fx, -(v-cy)/fy, -np.ones((h, w))], axis=-1) @ rot.T
        d = np.where(ray[..., 2] < -0.05, (-2 - true_origin[2]) / ray[..., 2], 0.)
        mm = np.rint(np.clip(d, 0, 8) * 1000).astype('<u2')
        mask = np.zeros((h//2, w//2), dtype='u1')
        conf = np.full((h, w), 2, dtype='u1')
        if later:
            # Both are within the association gate and masquerade as a second wall if admitted.
            mask[:, :w//12] = 255
            mm[:, :2*(w//12)] -= 120
            conf[:, -12:] = 1
            mm[:, -12:] -= 150
            if foreground:
                mm[:] = np.rint(d*600).astype('<u2')
        pose = np.eye(4)
        pose[:3, :3] = frame @ rot
        reported = true_origin + [0, 0, slip if later else 0]
        pose[:3, 3] = frame @ reported + offset
        name = f'{i:08d}'
        r = dict(id=i, timestamp=clock+t, imageWidth=w*3, imageHeight=h*2, depthWidth=w, depthHeight=h,
                 fx=fx*3, fy=fy*2, cx=cx*3, cy=cy*2, cameraToWorld=pose.flatten(order='F').tolist(),
                 depthFile=name+'.depth.bin', confidenceFile=name+'.confidence.bin', peopleMaskFile=name+'.people.bin',
                 peopleMaskWidth=w//2, peopleMaskHeight=h//2)
        for key, data in [('depthFile', mm), ('confidenceFile', conf), ('peopleMaskFile', mask)]:
            (raw / r[key]).write_bytes(data.tobytes())
        (raw / (name+'.json')).write_text(json.dumps(r))
        rows.append(dict(kind='ar_frame', elapsedSeconds=t+1.,
                         payload={'camera': {'arTimestampSeconds': clock+t, 'tracking': 'normal'}}))
    for t in (12., 12.6):
        rows.append(dict(kind='ar_frame', elapsedSeconds=t+1., payload={
            'camera': {'arTimestampSeconds': clock+t, 'tracking': 'limited_relocalizing'}}))
    rows.extend([dict(kind='lifecycle', elapsedSeconds=40., payload={'event': 'finishRequested'}),
                 dict(kind='terminal', elapsedSeconds=41., payload={'outcome': 'completed'})])
    (part / 'diagnostics.ndjson').write_text(''.join(json.dumps(row)+'\n' for row in sorted(rows, key=lambda r: r['elapsedSeconds'])))
    return part


def run(*args):
    result = subprocess.run([sys.executable, str(SCRIPT), *map(str, args)], capture_output=True, text=True)
    if result.returncode:
        raise AssertionError(result.stderr)
    return result.stdout


def single(part, *args):
    return json.loads(run('--json', part, *args))['parts'][0]


class ScanPassTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_two_part_cli_separates_injected_slip_from_physical_camera_motion(self):
        control = archive(self.root / 'quick')
        injected = archive(self.root / 'slow', slip=.08, change_origin=True)
        a, b = json.loads(run(control, injected, '--json'))['parts']
        for r in (a, b):
            self.assertLess(r['baseline']['p90_cm'], .15)
            self.assertEqual(r['revisit']['pairs'], 3)
            self.assertEqual(r['diagnostics']['capture_s'], 39.5)
            self.assertIsNone(r['diagnostics']['terminal_tracking'])
            self.assertIsNone(r['diagnostics']['terminal_wall_fits'])
            self.assertEqual(r['diagnostics']['wall_fit_events'], [])
            interval = next(i for i in r['diagnostics']['intervals'] if i['state'] == 'limited_relocalizing')
            self.assertEqual((interval['start_s'], interval['end_s']), (13., 13.6))
            self.assertIn([13.6, 38.0], r['diagnostics']['gaps'])
            self.assertEqual(r['windows'][-1]['start_s'], 30.)
            self.assertGreaterEqual(r['pair_details']['revisit'][0]['b_s'], 38.)
            self.assertLess(r['pair_details']['revisit'][0]['a_s'], 4.)
        self.assertLess(a['revisit']['p90_cm'], .15)
        self.assertAlmostEqual(b['revisit']['median_cm'], 8., delta=.15)
        report = run(control, injected)
        self.assertIn('B minus A:', report)
        self.assertIn('13–13.6 s  limited_relocalizing', report)

    def test_pace_includes_dwell_and_excludes_gaps_and_invalid_adjacent_commits(self):
        # The first pair is stationary, and three further eligible pairs have known 3D speeds.
        trace = [(0, 0, 0), (1, 1, 0), (2, 2, 1), (3, 3, 3), (5, 3.5, 45),
                 (6, 8, 600), (7, 8.5, None), (8, 8.75, 604), (9, 9.75, 607), (10, 9.5, 1000)]
        def write(name, scale):
            part = self.root / name
            part.mkdir()
            for i, t, distance in trace:
                pose = np.eye(4)
                if distance is not None:
                    pose[:3, 3] = [0, 0.6 * distance * scale, 0.8 * distance * scale]
                row = dict(timestamp=t, cameraToWorld=pose.flatten(order='F').tolist() if distance is not None else [])
                (part / f'{i}.json').write_text(json.dumps(row))
            return part
        slow, fast = write('slow', 1.), write('fast', 2.)
        r = json.loads(run(slow, fast, '--json'))
        a, b = (part['translation_speed'] for part in r['parts'])
        self.assertEqual((a['eligible_intervals'], a['unknown_intervals']), (4, 5))
        self.assertEqual(a['exclusions'], {'nonconsecutive or duplicate commit IDs': 1,
                         'nonpositive or above-limit time interval': 2, 'invalid pose or timestamp': 2})
        self.assertEqual((a['median_m_s'], a['p90_m_s']), (1.5, 2.7))
        self.assertEqual((b['median_m_s'], b['p90_m_s']), (3., 5.4))
        self.assertEqual(r['difference_b_minus_a_translation_speed_m_s'], {'median_m_s': 1.5, 'p90_m_s': 2.7})
        rendered = run(slow, fast)
        self.assertIn('4 intervals measured, 5 unknown', rendered)
        self.assertIn('B minus A camera translation speed: median +1.500 m/s, p90 +2.700 m/s', rendered)
        self.assertIn('Stationary dwell and pose jumps', r['translation_speed_interpretation'])

    def test_unanchored_raw_only_and_arbitrary_independent_origin(self):
        part = archive(self.root / 'scan', change_origin=True)
        (part / 'Scan.json').unlink()
        (part / 'diagnostics.ndjson').unlink()
        r = single(part / 'raw')
        self.assertEqual(r['diagnostics']['status'], 'missing')
        self.assertEqual(r['clock'], 'first raw pose')
        self.assertIn('unanchored', r['surface_basis'])
        self.assertEqual(r['revisit']['pairs'], 3)
        self.assertLess(r['revisit']['p90_cm'], .15)

    def test_dwell_reverse_or_occluder_does_not_establish_a_revisit(self):
        for label, options in [('dwell', {'departure': False}), ('oblique', {'angle': 45}),
                               ('reverse', {'angle': 180}),
                               ('occlusion', {'foreground': True})]:
            with self.subTest(label=label):
                part = archive(self.root / label, **options)
                r = single(part)
                self.assertIsNone(r['revisit']['median_cm'])
                if label == 'dwell':
                    self.assertGreater(r['coverage']['long_gap_without_observed_departure_targets'], 0)
                if label == 'oblique':
                    self.assertGreater(r['windows'][-1]['usable_frames'], 0)

    def test_nearby_parallel_views_require_projected_overlap(self):
        part = archive(self.root / 'disjoint', angle=-6)
        for path in (part / 'raw').glob('*.json'):
            r = json.loads(path.read_text())
            r['fx'] *= 8
            if r['id'] >= 4:
                r['cameraToWorld'][12] -= 1.35
            # Test disjoint footprints on a flat wall with exact frontoparallel depth.
            if r['id'] != 3:
                r['cameraToWorld'][:12] = np.eye(4).flatten(order='F')[:12].tolist()
                mm = round((2 + r['cameraToWorld'][14]) * 1000)
                (path.parent / r['depthFile']).write_bytes(np.full((60, 80), mm, dtype='<u2').tobytes())
            path.write_text(json.dumps(r))
        r = single(part)
        self.assertGreater(r['coverage']['revisit_attempted_pairs'], 0)
        self.assertEqual(r['revisit']['pairs'], 0)
        self.assertEqual(r['baseline']['pairs'], 4)

    def test_missing_depth_on_the_departure_and_frame_cap(self):
        part = archive(self.root / 'capped', slip=.08)
        (part / 'raw' / '00000003.depth.bin').unlink()
        r = single(part, '--max-frames', 6)
        self.assertEqual(r['coverage']['timed_poses'], 7)
        self.assertEqual(r['coverage']['inspected_frames'], 6)
        self.assertEqual(r['windows'][0]['timed_poses'], 4)
        self.assertAlmostEqual(r['revisit']['median_cm'], 8., delta=.15)

    def test_mapped_opening_does_not_count_as_stationary_wall(self):
        part = archive(self.root / 'door')
        scan = json.loads((part / 'Scan.json').read_text())
        wall = scan['floorPlan']['features'][0]
        scan['floorPlan']['features'].append({**wall, 'kind': 'door'})
        (part / 'Scan.json').write_text(json.dumps(scan))
        r = single(part)
        self.assertEqual(r['coverage']['eligible_wall_samples'], 0)
        self.assertEqual(r['revisit']['pairs'], 0)

    def test_missing_confidence_masks_corrupt_sidecar_and_isolated_observation(self):
        part = archive(self.root / 'incomplete')
        (part / 'raw' / '00000004.confidence.bin').unlink()
        (part / 'raw' / '00000005.people.bin').write_bytes(b'')
        r = single(part)
        self.assertIsNone(r['revisit']['median_cm'])  # last frame is usable but has no local corroboration
        self.assertEqual(r['exclusions']['missing or invalid confidenceFile'], 1)
        self.assertEqual(r['exclusions']['missing or invalid peopleMaskFile'], 1)
        self.assertGreater(r['coverage']['revisit_attempted_pairs'], 0)

    def test_unmasked_secondary_analysis_requires_truly_absent_mask_metadata(self):
        part = archive(self.root / 'optional-masks')
        def edit(i, update):
            path = part / 'raw' / f'{i:08d}.json'
            r = json.loads(path.read_text())
            update(r)
            path.write_text(json.dumps(r))
        def omit(r):
            (part / 'raw' / r['peopleMaskFile']).unlink()
            for key in ('peopleMaskFile', 'peopleMaskWidth', 'peopleMaskHeight'):
                del r[key]
        for i in (4, 5, 6):
            edit(i, omit)
        default = single(part)
        self.assertEqual(default['mask_policy'], 'require_mask')
        self.assertEqual(default['coverage']['unmasked_usable_frames'], 0)
        self.assertEqual(default['exclusions']['missing peopleMaskFile'], 3)
        self.assertEqual(default['revisit']['pairs'], 0)
        opt = single(part, '--allow-unmasked')
        c = opt['coverage']
        self.assertEqual(opt['mask_policy'], 'allow_unmasked')
        self.assertEqual(c['unmasked_usable_frames'], 3)
        self.assertEqual(c['masked_depth_grid_samples'] + c['unmasked_depth_grid_samples'], c['depth_grid_samples'])
        self.assertEqual(c['masked_eligible_wall_samples'] + c['unmasked_eligible_wall_samples'], c['eligible_wall_samples'])
        self.assertGreater(c['unmasked_high_confidence_in_range'], 0)
        self.assertEqual(opt['revisit']['pairs_with_unmasked_endpoint'], opt['revisit']['pairs'])
        self.assertEqual(opt['revisit']['samples_with_unmasked_endpoint'], opt['revisit']['matched_samples'])
        self.assertGreater(opt['revisit']['matched_samples'], 0)
        self.assertIn('Secondary analysis', run(part, '--allow-unmasked'))
        # Explicit nulls, partial declarations and missing files are damaged records. Each must stay excluded.
        edit(4, lambda r: r.update(peopleMaskFile=None))
        edit(5, lambda r: r.update(peopleMaskWidth=40, peopleMaskHeight=30))
        edit(6, lambda r: r.update(peopleMaskWidth=40, peopleMaskHeight=30, peopleMaskFile='missing.bin'))
        (part / 'raw' / '00000000.people.bin').write_bytes(bytes([1]) * (40 * 30))
        (part / 'raw' / '00000001.confidence.bin').write_bytes(bytes([1]) * (80 * 60))
        damaged = single(part, '--allow-unmasked')
        self.assertEqual(damaged['coverage']['unmasked_usable_frames'], 0)
        self.assertEqual(damaged['exclusions']['invalid peopleMask dimensions'], 1)
        self.assertEqual(damaged['exclusions']['missing or invalid peopleMaskFile'], 2)
        self.assertEqual(damaged['coverage']['masked_usable_frames'], 1)
        self.assertEqual(damaged['revisit']['pairs'], 0)

    def test_all_pixels_masked_or_low_confidence(self):
        part = archive(self.root / 'masked')
        for p in (part / 'raw').glob('*.people.bin'):
            p.write_bytes(bytes([1])*p.stat().st_size)
        self.assertEqual(single(part)['coverage']['usable_frames'], 0)
        for p in (part / 'raw').glob('*.people.bin'):
            p.write_bytes(bytes(p.stat().st_size))
        for p in (part / 'raw').glob('*.confidence.bin'):
            p.write_bytes(bytes([1])*p.stat().st_size)
        self.assertEqual(single(part)['coverage']['usable_frames'], 0)

    def test_native_sibling_diagnostics_mismatched_id_and_missing_raw(self):
        part = archive(self.root / 'Scans' / 'part')
        scan_id = json.loads((part / 'Scan.json').read_text())['id']
        logs = self.root / 'ScanDiagnostics'
        logs.mkdir()
        log = logs / (scan_id+'.ndjson')
        (part / 'diagnostics.ndjson').rename(log)
        with log.open('a') as target:
            target.write('{')  # partial last line of interrupted archive
        self.assertEqual(single(part)['diagnostics']['invalid_records'], 1)
        other = archive(self.root / 'other')
        r = single(part, '--diagnostics', other / 'diagnostics.ndjson')
        self.assertIn('mismatch', r['diagnostics']['status'])
        self.assertEqual(r['clock'], 'first raw pose')
        empty = self.root / 'empty'
        empty.mkdir()
        r = single(empty, '--diagnostics', log)
        self.assertEqual(r['coverage']['commits'], 0)
        self.assertIsNone(r['translation_speed']['median_m_s'])
        self.assertIsNone(r['revisit']['p90_cm'])
        self.assertGreater(r['diagnostics']['ar_samples'], 0)

    def test_build20_terminal_tracks_dropped_polls_independently(self):
        # No frame or lifecycle records survived. The terminal still carries poll accounting.
        part = self.root / 'terminal'
        part.mkdir()
        states = dict(normal={'polls': 12, 'intervalSeconds': 5.5},
                      limited={'polls': 5, 'intervalSeconds': 2.},
                      unavailable={'polls': 2, 'intervalSeconds': .5},
                      unknown={'polls': 1, 'intervalSeconds': 0.})
        continuity = dict(**states, windowStartSeconds=1., windowEndSeconds=20., gapSeconds=8.,
                          gapCount=2, longestGapSeconds=5.2, longestGapStartSeconds=4., relocalizingPolls=3,
                          relocalizingIntervalSeconds=1., transitionIntervals=3, transitionSeconds=1.5)
        wall_id = str(uuid4()).upper()
        event = dict(wallID=wall_id, referenceElapsedSeconds=2., elapsedSeconds=8., axisChangeDegrees=3.4,
                     perpendicularShiftMeters=.06, overlapMeters=2.25)
        peak = dict(event, referenceElapsedSeconds=8., elapsedSeconds=19., perpendicularShiftMeters=.14)
        fits = dict(comparableFits=20, revisions=4, eventsOffered=2, strongest=[peak])
        terminal = dict(kind='terminal', elapsedSeconds=22., payload={
            'producer': {'trackingContinuity': continuity, 'framesDroppedByQueue': 5, 'wallFits': fits},
            'sampleRecordsDroppedBySize': 15, 'outcome': 'partial'})
        log = part / 'diagnostics.ndjson'
        records = [dict(kind='wall_fit_revision', elapsedSeconds=8., payload=event), terminal]
        log.write_text(''.join(json.dumps(row) + '\n' for row in records))
        d = single(part)['diagnostics']
        self.assertEqual(d['ar_samples'], 0)
        self.assertEqual(d['intervals'], [])
        self.assertEqual(d['terminal_tracking'], continuity)
        self.assertEqual(d['terminal_wall_fits'], fits)
        self.assertEqual(d['wall_fit_events'], [event])
        self.assertEqual(d['capture_s'], 19.)
        self.assertEqual(d['dropped_log_records']['framesDroppedByQueue'], 5)
        report = run(part)
        self.assertIn('limited: 5 polls, 2 s', report)
        self.assertIn('3 relocalizing polls; 2 gaps totaling 8 s', report)
        self.assertIn('1 s between adjacent relocalizing polls (included in limited tracking).', report)
        self.assertIn('4 revisions across 20 comparable fits. Timed events offered 2, recorded 1.', report)
        self.assertIn(f'Strongest retained: wall {wall_id} at 8–19 s, axis change 3.4°, perpendicular shift 14 cm over 2.25 m', report)
        self.assertIn(f'Timed event: wall {wall_id} at 2–8 s', report)
        self.assertIn('Their cause remains undetermined.', report)
        # An earlier producer has only polls. Never infer a relocalization duration or wall count.
        del continuity['relocalizingIntervalSeconds'], terminal['payload']['producer']['wallFits']
        log.write_text(json.dumps(terminal) + '\n')
        old = single(part)['diagnostics']
        self.assertNotIn('relocalizingIntervalSeconds', old['terminal_tracking'])
        self.assertIsNone(old['terminal_wall_fits'])
        old_text = run(part)
        self.assertNotIn('s between adjacent relocalizing polls', old_text)
        self.assertNotIn('comparable fits', old_text)
        # An incomplete file may contain a timed revision without any terminal summary.
        log.write_text(json.dumps(records[0]) + '\n')
        truncated = single(part)['diagnostics']
        self.assertIsNone(truncated['terminal_wall_fits'])
        self.assertEqual(truncated['wall_fit_events'], [event])

    def test_old_log_truncated_during_capture_has_unmeasured_tail(self):
        part = archive(self.root / 'old')
        log = part / 'diagnostics.ndjson'
        rows = [json.loads(line) for line in log.read_text().splitlines()]
        kept = [r for r in rows if r['kind'] != 'ar_frame' or r['elapsedSeconds'] < 3]
        log.write_text(''.join(json.dumps(r) + '\n' for r in kept))
        d = single(part)['diagnostics']
        self.assertEqual(d['unsampled_capture_edges'][-1], [2.4, 40.0])
        self.assertIsNone(d['terminal_tracking'])


if __name__ == '__main__':
    unittest.main()
