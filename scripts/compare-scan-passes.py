#!/usr/bin/env python3
"""Offline comparison of repeated LiDAR observations in OpenWalkthrough saved parts."""

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import json
import math
from pathlib import Path
import sys
from uuid import UUID

try:
    import numpy as np
except ImportError:
    np = None


SHORT = 2.0       # maximum short-baseline separation, seconds
REVISIT = 10.0    # minimum return separation, seconds
WINDOW = 30.0
NEAR = 1.2        # maximum candidate camera separation, meters
COS_VIEW = math.cos(math.radians(25))
MAX_DEPTH_DIFF = 0.30   # visibility/association gate, meters along camera Z
STABLE = 0.03           # local corroboration, meters normal to the surface
MIN_HITS = 12
LIMITS = ('Larger revisit errors locate disagreement. Occlusion, moving planar objects, depth error, and '
          'pose error can produce it. The 30 cm visibility gate and limited views can hide large slips or '
          'motion along a wall. Phone speed alone cannot identify the cause.')
MASK_DEFAULT = 'Default analysis requires a valid people mask for every depth frame.'
MASK_SECONDARY = ('Secondary analysis includes high-confidence depth where the recording omitted all people-mask fields. '
                  'People may be present in those samples. Declared masks must pass validation and are applied.')
PACE_SCOPE = ("Camera translation speed uses recorded 3D poses of consecutive commit IDs up to 2 s apart. "
              "Stationary dwell and pose jumps affect the distribution. Speed alone cannot explain geometry disagreement.")
WALL_FIT_SCOPE = ("RoomPlan wall-fit changes compare two estimates of the same wall over their shared span. "
                  "Their cause remains undetermined.")
TRACKING = {
    'Tracking normally': 'normal', 'Tracking unavailable': 'not_available',
    'Initializing tracking': 'limited_initializing', 'Limited · slow down': 'limited_excessive_motion',
    'Limited · aim at more detail': 'limited_insufficient_features',
    'Relocating · revisit a known area': 'limited_relocalizing', 'Limited tracking': 'limited_unknown',
    'Tracking status unknown': 'unknown',
}


def number(x):
    return type(x) in (float, int) and math.isfinite(x)


def identity(x):
    try:
        return str(UUID(str(x)))
    except ValueError:
        return None


def load_object(path):
    result = json.loads(path.read_bytes())
    if not isinstance(result, dict):
        raise ValueError('expected a JSON object')
    return result


def diagnostic_file(part, scan_id, override):
    if override:
        return override
    paths = list(part.glob('*.ndjson'))
    if scan_id:
        for root in (part.parent, part.parent.parent):
            for name in (scan_id.lower(), scan_id.upper()):
                path = root / 'ScanDiagnostics' / (name + '.ndjson')
                if path.is_file():
                    paths.append(path)
        matching = [p for p in paths if identity(p.stem) == scan_id]
        if matching:
            return matching[0]
    if len(paths) == 1:
        return paths[0]
    if paths:
        raise ValueError('multiple diagnostic logs; select one with --diagnostics-a/b')
    return None


def empty_diagnostics(status):
    return {'status': status, 'intervals': [], 'gaps': [], 'unsampled_capture_edges': [], 'ar_samples': 0,
            'last_record_s': None, 'capture_s': None, 'outcome': None, 'invalid_records': 0,
            'terminal_tracking': None, 'dropped_log_records': {}, 'terminal_wall_fits': None, 'wall_fit_events': []}


def terminal_tracking(payload):
    producer = payload.get('producer')
    if not isinstance(producer, dict):
        producer = {}
    drops = {}
    for record, names in ((producer, ('framesDroppedByQueue', 'controlsDroppedByQueue', 'roomUpdatesDroppedByQueue')),
                          (payload, ('sampleRecordsDroppedBySize', 'controlRecordsDroppedBySize'))):
        for key in names:
            if type(record.get(key)) is int and record[key] >= 0:
                drops[key] = record[key]
    source = producer.get('trackingContinuity')
    if not isinstance(source, dict):
        return None, drops
    totals = {}
    for state in ('normal', 'limited', 'unavailable', 'unknown'):
        s = source.get(state)
        if isinstance(s, dict):
            counts = {k: s[k] for k in ('polls', 'intervalSeconds') if number(s.get(k)) and s[k] >= 0}
            if counts:
                totals[state] = counts
    for k in ('gapCount', 'gapSeconds', 'longestGapSeconds', 'longestGapStartSeconds', 'relocalizingPolls',
              'relocalizingIntervalSeconds', 'transitionIntervals', 'transitionSeconds', 'unobservedEdgeSeconds',
              'windowStartSeconds', 'windowEndSeconds',
              'firstPollSeconds', 'lastPollSeconds'):
        if number(source.get(k)) and source[k] >= 0:
            totals[k] = source[k]
    return totals or None, drops


def wall_revision(record, event_time=None):
    if not isinstance(record, dict) or not identity(record.get('wallID')):
        return None
    time = record.get('elapsedSeconds', event_time)
    if not number(time) or time < 0:
        return None
    revision = {'wallID': record['wallID'], 'elapsedSeconds': time}
    for key in ('referenceElapsedSeconds', 'axisChangeDegrees', 'perpendicularShiftMeters', 'overlapMeters'):
        v = record.get(key)
        if not number(v) or v < 0:
            continue
        if (key == 'axisChangeDegrees' and v > 90) or (key == 'referenceElapsedSeconds' and v > time):
            continue
        revision[key] = v
    return revision


def terminal_wall_fits(payload):
    producer = payload.get('producer')
    fits = producer.get('wallFits') if isinstance(producer, dict) else None
    if not isinstance(fits, dict):
        return None
    result = {k: fits[k] for k in ('comparableFits', 'revisions', 'eventsOffered')
              if type(fits.get(k)) is int and fits[k] >= 0}
    if isinstance(fits.get('strongest'), list):
        peaks = (wall_revision(item) for item in fits['strongest'][:3])
        result['strongest'] = [peak for peak in peaks if peak is not None]
    return result or None


def diagnostics(path, scan_id):
    if path is None:
        return empty_diagnostics('missing'), None
    report = empty_diagnostics('available')
    marks, offsets, lifecycle = [], [], {}
    with path.open('rb') as stream:
        for line in stream:
            try:
                row = json.loads(line)
                t, kind, p = row['elapsedSeconds'], row['kind'], row['payload']
                if not number(t) or t < 0 or not isinstance(p, dict):
                    raise ValueError
                if kind == 'header' and scan_id and p.get('runID') and identity(p['runID']) != scan_id:
                    return empty_diagnostics('scan ID mismatch; diagnostics excluded'), None
                if kind == 'ar_frame':
                    camera = p['camera']
                    state = camera['tracking']
                    if not isinstance(state, str):
                        raise ValueError
                    marks.append((t, state))
                    report['ar_samples'] += 1
                    if number(camera.get('arTimestampSeconds')):
                        offsets.append(t - camera['arTimestampSeconds'])
                elif kind == 'observation' and p.get('name') == 'tracking_changed':
                    marks.append((t, TRACKING.get(p.get('detail'), 'unknown')))
                elif kind == 'observation' and p.get('name') == 'frame_gap':
                    marks.append((t, 'frame_gap'))
                elif kind == 'lifecycle':
                    lifecycle[p['event']] = t
                    if p['event'] in ('interrupted', 'interruptionEnded'):
                        marks.append((t, p['event']))
                elif kind == 'wall_fit_revision':
                    revision = wall_revision(p, event_time=t)
                    if revision is None:
                        raise ValueError
                    report['wall_fit_events'].append(revision)
                elif kind == 'terminal':
                    report['outcome'] = p.get('outcome')
                    report['terminal_tracking'], report['dropped_log_records'] = terminal_tracking(p)
                    report['terminal_wall_fits'] = terminal_wall_fits(p)
                report['last_record_s'] = max(t, report['last_record_s'] or 0)
            except (ValueError, KeyError, TypeError, UnicodeError):
                report['invalid_records'] += 1
    start, end = lifecycle.get('scanning'), lifecycle.get('finishRequested', lifecycle.get('captureEnded'))
    totals = report['terminal_tracking'] or {}
    if start is None:
        start = totals.get('windowStartSeconds')
    if end is None:
        end = totals.get('windowEndSeconds')
    if start is not None and end is not None and end >= start:
        report['capture_s'] = round(end - start, 3)
        times = [t for t, state in marks if start <= t <= end and state not in ('frame_gap', 'interrupted', 'interruptionEnded')]
        edges = [(start, min(times)), (max(times), end)] if times else [(start, end)]
        report['unsampled_capture_edges'] = [[round(a, 3), round(b, 3)] for a, b in edges if b > a]
    # Consecutive observations bound an interval. A sample never covers an arbitrary log gap.
    previous = None
    for t, state in sorted(marks, key=lambda mark: mark[0]):
        if previous is not None and t - previous > SHORT:
            report['gaps'].append([round(previous, 3), round(t, 3)])
        intervals = report['intervals']
        if intervals and intervals[-1]['state'] == state and t - previous <= SHORT:
            intervals[-1]['end_s'] = round(t, 3)
            intervals[-1]['observations'] += 1
        else:
            intervals.append(dict(state=state, start_s=round(t, 3), end_s=round(t, 3), observations=1))
        previous = t
    # Callback latency causes a small positive offset. Avoid aligning unrelated/discontinuous clocks.
    offset = float(np.median(offsets)) if offsets and np.ptp(offsets) <= 1.0 else None
    return report, offset


@dataclass
class Camera:
    timestamp: float
    rotation: object
    origin: object
    metadata: dict

    @classmethod
    def read(cls, path):
        r = load_object(path)
        if not number(r.get('timestamp')):
            raise ValueError
        packed = np.asarray(r['cameraToWorld'], dtype=float)
        if packed.shape != (16,):
            raise ValueError
        pose = packed.reshape((4, 4), order='F')
        rot = pose[:3, :3]
        if (not np.isfinite(pose).all() or not np.allclose(pose[3], [0, 0, 0, 1], atol=1e-5)
                or not np.allclose(rot.T @ rot, np.eye(3), atol=0.002) or np.linalg.det(rot) < 0):
            raise ValueError
        return cls(r['timestamp'], rot, pose[:3, 3], r)


class EvidenceError(ValueError):
    pass


def size(record, prefix):
    w, h = (record.get(prefix + axis) for axis in ('Width', 'Height'))
    if any(type(v) is not int or not 1 <= v <= 16384 for v in (w, h)):
        raise EvidenceError('invalid ' + prefix + ' dimensions')
    return w, h


def raster(raw, record, key, dtype, width, height):
    name = record.get(key)
    if not isinstance(name, str) or not name or Path(name).name != name:
        raise EvidenceError('missing or invalid ' + key)
    path = raw / name
    try:
        if path.is_symlink() or path.stat().st_size != width * height * np.dtype(dtype).itemsize:
            raise EvidenceError('invalid ' + key)
        return np.fromfile(path, dtype=dtype).reshape(height, width)
    except (OSError, ValueError) as exc:
        raise EvidenceError('missing or invalid ' + key) from exc


def plan_segments(scan):
    segments = []
    plan = scan.get('floorPlan')
    if not isinstance(plan, dict) or not isinstance(plan.get('features'), list):
        return []
    for f in plan['features']:
        if not isinstance(f, dict) or f.get('kind') not in ('wall', 'door', 'opening', 'window'):
            continue
        try:
            line = np.array(f['outline'], dtype=float)
            bottom, top = f.get('bottomY'), f.get('topY')
            if line.shape != (2, 2) or not np.isfinite(line).all():
                continue
            axis = line[1] - line[0]
            length = np.linalg.norm(axis)
            if length < 0.10:
                continue
            segments.append((f['kind'], line[0], axis / length, length,
                             bottom if number(bottom) else -np.inf, top if number(top) else np.inf))
        except (KeyError, ValueError, TypeError):
            continue
    return segments if any(s[0] == 'wall' for s in segments) else []


def surface_ids(points, normals, valid, segments):
    if not segments:
        return valid.astype(np.int32)  # Unanchored vertical planar candidates.
    labels = np.zeros(valid.shape, dtype=np.int32)
    excluded = np.zeros(valid.shape, dtype=bool)
    xz, nxz = points[..., [0, 2]], normals[..., [0, 2]]
    for key, (kind, start, axis, length, bottom, top) in enumerate(segments, 1):
        normal = np.array([axis[1], -axis[0]])
        delta = xz - start
        along = delta @ axis
        inside = (valid & (abs(delta @ normal) <= MAX_DEPTH_DIFF) & (along >= 0) & (along <= length)
                  & (points[..., 1] >= bottom) & (points[..., 1] <= top))
        if kind != 'wall':
            excluded |= inside
            continue
        inside &= abs(nxz @ normal) >= math.cos(math.radians(15))
        excluded |= inside & (labels != 0)
        labels[inside] = key
    labels[excluded] = 0
    return labels


@dataclass
class View:
    camera: Camera
    intrinsics: tuple
    width: int
    height: int
    points: object
    normals: object
    labels: object
    stable: object
    masked: bool


def build_view(raw, camera, segments, counts, allow_unmasked):
    r = camera.metadata
    w, h = size(r, 'depth')
    iw, ih = size(r, 'image')
    if not all(number(r.get(k)) for k in ('fx', 'fy', 'cx', 'cy')) or r['fx'] <= 0 or r['fy'] <= 0:
        raise EvidenceError('invalid intrinsics')
    fx, fy, cx, cy = r['fx'] * w / iw, r['fy'] * h / ih, r['cx'] * w / iw, r['cy'] * h / ih
    depth = raster(raw, r, 'depthFile', '<u2', w, h)
    conf = raster(raw, r, 'confidenceFile', 'u1', w, h)
    declared = any(key in r for key in ('peopleMaskFile', 'peopleMaskWidth', 'peopleMaskHeight'))
    if declared:
        mw, mh = size(r, 'peopleMask')
        mask = raster(raw, r, 'peopleMaskFile', 'u1', mw, mh)
    elif not allow_unmasked:
        raise EvidenceError('missing peopleMaskFile')
    nw, nh = min(w, 48), min(h, 36)
    if min(nw, nh) < 5:
        raise EvidenceError('depth grid too small')
    u, v = np.meshgrid(((2 * np.arange(nw) + 1) * w) // (2 * nw), ((2 * np.arange(nh) + 1) * h) // (2 * nh))
    d = depth[v, u] * 0.001
    clean = (conf[v, u] == 2) & (d >= 0.25) & (d <= 5.0)
    if declared:
        mask_y, mask_x = (2 * v + 1) * mh // (2 * h), (2 * u + 1) * mw // (2 * w)
        clean &= mask[mask_y, mask_x] == 0
        counts['masked_depth_grid_samples'] += d.size
        counts['high_confidence_nonperson_in_range'] += int(clean.sum())
    else:
        counts['unmasked_depth_grid_samples'] += d.size
        counts['unmasked_high_confidence_in_range'] += int(clean.sum())
    counts['depth_grid_samples'] += d.size
    local = np.stack(((u - cx) * d / fx, -(v - cy) * d / fy, -d), axis=-1)
    rel = local @ camera.rotation.T
    normals = np.zeros_like(rel)
    core = rel[1:-1, 1:-1]
    n = np.cross(rel[1:-1, 2:] - rel[1:-1, :-2], rel[2:, 1:-1] - rel[:-2, 1:-1])
    n /= np.maximum(np.linalg.norm(n, axis=-1, keepdims=True), 1e-10)
    normals[1:-1, 1:-1] = n
    # Only smooth vertical patches. All nine neighboring rays must see clean, coplanar depth.
    face = abs((n * core).sum(axis=-1)) >= 0.5 * np.linalg.norm(core, axis=-1)
    interior = face & (abs(n[..., 1]) <= math.sin(math.radians(15)))
    for y in range(3):
        for x in range(3):
            neighbor = rel[y:y+nh-2, x:x+nw-2] - core
            interior &= clean[y:y+nh-2, x:x+nw-2] & (abs((neighbor * n).sum(axis=-1)) <= 0.015)
    valid = np.zeros(clean.shape, dtype=bool)
    valid[1:-1, 1:-1] = interior
    labels = surface_ids(rel + camera.origin, normals, valid, segments)
    eligible = int(np.count_nonzero(labels))
    counts['eligible_wall_samples'] += eligible
    counts['masked_eligible_wall_samples' if declared else 'unmasked_eligible_wall_samples'] += eligible
    if eligible < MIN_HITS:
        raise EvidenceError('too few eligible wall samples')
    # Store relative points; translation cancels in reprojection even with a distant AR origin.
    return View(camera, (fx, fy, cx, cy), w, h, rel.astype('f4'), normals.astype('f4'), labels, np.zeros_like(valid), declared)


def correspondence(source, target, revisit):
    keep = (source.labels > 0) & (source.stable if revisit else True)
    si = np.flatnonzero(keep)
    vector = source.points.reshape(-1, 3)[si] + (source.camera.origin - target.camera.origin)
    local = vector @ target.camera.rotation
    z = -local[:, 2]
    fx, fy, cx, cy = target.intrinsics
    u = cx + fx * local[:, 0] / np.maximum(z, 1e-6)
    v = cy - fy * local[:, 1] / np.maximum(z, 1e-6)
    visible = (z > 0) & (u >= 0) & (u < target.width) & (v >= 0) & (v < target.height)
    si, vector, z, u, v = (a[visible] for a in (si, vector, z, u, v))
    nh, nw = target.labels.shape
    x = np.floor((u + 0.5) * nw / target.width).astype(int).clip(0, nw - 1)
    y = np.floor((v + 0.5) * nh / target.height).astype(int).clip(0, nh - 1)
    ti = y * nw + x
    n = target.normals[y, x]
    point = target.points[y, x]
    separation = vector - point
    src_ray = source.points.reshape(-1, 3)[si]
    view_dot = (src_ray * vector).sum(axis=1)
    # Same physical face, same viewing side, and nearby measured range. Projective occlusion
    # and bad associations beyond the range gate are unmeasured, including very large slips.
    ok = ((target.labels[y, x] == source.labels.flat[si])
          & ((n * source.normals.reshape(-1, 3)[si]).sum(axis=1) >= math.cos(math.radians(15)))
          & (view_dot >= COS_VIEW * np.linalg.norm(src_ray, axis=1) * np.linalg.norm(vector, axis=1))
          & (abs(separation @ target.camera.rotation[:, 2]) <= MAX_DEPTH_DIFF))
    if revisit:
        ok &= target.stable[y, x]
    si, ti, n, separation = (a[ok] for a in (si, ti, n, separation))
    if len(si) < MIN_HITS:
        return None
    # Nearer cameras can map multiple source rays to one target cell. Count that cell once.
    distinct, index = np.unique(ti, return_index=True)
    if len(distinct) < MIN_HITS or np.ptp(distinct % nw) < 3 or np.ptp(distinct // nw) < 3:
        return None
    error = abs((separation[index] * n[index]).sum(axis=1))
    return si[index], distinct, error


def selected_indices(total, maximum):
    if total <= maximum:
        return range(total)
    # Keep adjacent triplets to retain local baselines across the entire scan.
    starts = np.linspace(0, total - 3, maximum // 3, dtype=int)
    return [i + j for i in starts for j in range(3)]


def measure(cameras, indices, views, origin):
    rows = {'baseline': [], 'revisit': []}
    coverage = Counter()
    if not views:
        return rows, coverage
    t = np.array([c.timestamp for c in cameras])
    pos = np.array([c.origin for c in cameras])
    look = np.array([-c.rotation[:, 2] for c in cameras])
    selected = np.array(indices)
    departure = []
    for i in selected:
        moved = ((np.square(pos[i+1:] - pos[i]).sum(axis=1) > NEAR**2)
                 | ((look[i+1:] @ look[i]) < math.cos(math.radians(50))))
        away = np.flatnonzero(moved)
        departure.append(i + 1 + away[0] if len(away) else len(t))
    departure = np.asarray(departure)
    for mode in rows:  # baseline matches first establish per-sample short-time support
        for b, target in enumerate(views):
            j = selected[b]
            earlier = selected[:b]
            dt = t[j] - t[earlier]
            distance2 = np.square(pos[earlier] - pos[j]).sum(axis=1)
            similar = (distance2 <= NEAR**2) & ((look[earlier] @ look[j]) >= COS_VIEW)
            if mode == 'baseline':
                refs = np.flatnonzero(similar & (dt > 0) & (dt <= SHORT))[::-1][:3]
            else:
                near = similar & (dt >= REVISIT)
                candidates = np.flatnonzero(near & (departure[:b] < j))
                if near.any() and not len(candidates):
                    coverage['long_gap_without_observed_departure_targets'] += 1
                if not len(candidates):
                    continue
                # At most one pair per target. Try nearest, oldest, then most recent suitable view.
                refs = dict.fromkeys((candidates[np.argmin(distance2[candidates])], candidates[0], candidates[-1]))
            if len(refs):
                coverage[mode + '_candidate_targets'] += 1
            for a in refs:
                coverage[mode + '_attempted_pairs'] += 1
                result = correspondence(views[a], target, mode == 'revisit')
                if result is None:
                    continue
                si, ti, error = result
                if mode == 'baseline':
                    stable = error <= STABLE
                    views[a].stable.flat[si[stable]] = True
                    target.stable.flat[ti[stable]] = True
                median, p90 = np.percentile(error * 100, [50, 90])
                rows[mode].append(dict(a_s=round(float(t[earlier[a]] - origin), 3), b_s=round(float(t[j] - origin), 3),
                                       samples=len(ti), unmasked_endpoint=not (views[a].masked and target.masked),
                                       median_cm=round(float(median), 3), p90_cm=round(float(p90), 3)))
                break
    return rows, coverage


def summary(pairs):
    unmasked = [p for p in pairs if p['unmasked_endpoint']]
    return {'pairs': len(pairs), 'matched_samples': sum(p['samples'] for p in pairs),
            'pairs_with_unmasked_endpoint': len(unmasked), 'samples_with_unmasked_endpoint': sum(p['samples'] for p in unmasked),
            'median_cm': round(float(np.median([p['median_cm'] for p in pairs])), 3) if pairs else None,
            'p90_cm': round(float(np.percentile([p['p90_cm'] for p in pairs], 90)), 3) if pairs else None}


def translation_speed(commit_poses):
    speeds, excluded = [], Counter()
    id_counts = Counter(i for i, _ in commit_poses)
    for (i, a), (j, b) in zip(commit_poses, commit_poses[1:]):
        if j != i + 1 or id_counts[i] != 1 or id_counts[j] != 1:
            excluded['nonconsecutive or duplicate commit IDs'] += 1
            continue
        if a is None or b is None:
            excluded['invalid pose or timestamp'] += 1
            continue
        dt = b.timestamp - a.timestamp
        if not 0 < dt <= SHORT:
            excluded['nonpositive or above-limit time interval'] += 1
            continue
        speed = math.dist(a.origin, b.origin) / dt
        if math.isfinite(speed):
            speeds.append(speed)
        else:
            excluded['invalid speed'] += 1
    return {'eligible_intervals': len(speeds), 'unknown_intervals': sum(excluded.values()),
            'exclusions': dict(excluded), 'median_m_s': round(float(np.median(speeds)), 3) if speeds else None,
            'p90_m_s': round(float(np.percentile(speeds, 90)), 3) if speeds else None}


def window_index(elapsed):
    return math.floor(round(elapsed, 3) / WINDOW)


def analyze(part, log, maximum, allow_unmasked):
    if not part.is_dir():
        raise ValueError('part directory does not exist')
    raw = part / 'raw'
    if not raw.is_dir():
        raw = part
        if raw.name == 'raw':
            part = raw.parent
    issues = Counter()
    scan = {}
    if (part / 'Scan.json').is_file():
        try:
            scan = load_object(part / 'Scan.json')
        except (OSError, ValueError):
            issues['invalid Scan.json'] += 1
    scan_id = identity(scan.get('id')) or identity(part.name)
    diag, offset = diagnostics(diagnostic_file(part, scan_id, log), scan_id)
    segments = plan_segments(scan)
    commits = sorted((p for p in raw.glob('*.json') if p.stem.isascii() and p.stem.isdecimal()), key=lambda p: int(p.stem))
    cameras, commit_poses = [], []
    for path in commits:
        camera = None
        try:
            camera = Camera.read(path)
            if cameras and camera.timestamp <= cameras[-1].timestamp:
                raise ValueError
            cameras.append(camera)
        except (OSError, ValueError, TypeError, KeyError, OverflowError):
            issues['invalid pose, record or non-increasing timestamp'] += 1
        commit_poses.append((int(path.stem), camera))
    if cameras and offset is not None:
        if cameras[-1].timestamp + offset < -SHORT or cameras[0].timestamp + offset > diag['last_record_s'] + SHORT:
            issues['raw timestamps outside diagnostic timeline; clocks kept separate'] += 1
            offset = None
    origin = -offset if offset is not None else cameras[0].timestamp if cameras else 0
    counts = Counter(commits=len(commits), timed_poses=len(cameras), inspected_frames=0, usable_frames=0)
    recorder_stats = {}
    if (raw / 'manifest.json').is_file():
        try:
            stats = load_object(raw / 'manifest.json')['stats']
            if not isinstance(stats, dict):
                raise ValueError
            for k in ('offered', 'written', 'limitedTracking', 'missingDepth', 'throttled', 'backpressure', 'dropped'):
                if type(stats.get(k)) is int and stats[k] >= 0:
                    recorder_stats[k] = stats[k]
        except (KeyError, ValueError, OSError):
            issues['missing or invalid raw manifest stats'] += 1
    if type(scan.get('recordedFrames')) is int and scan['recordedFrames'] >= 0:
        counts['saved_scan_declared_frames'] = scan['recordedFrames']
    grouped = defaultdict(lambda: {'baseline': [], 'revisit': [], 'poses': 0, 'inspected': 0, 'usable': 0})
    for c in cameras:
        grouped[window_index(c.timestamp - origin)]['poses'] += 1
    views, indices = [], []
    for i in selected_indices(len(cameras), maximum):
        counts['inspected_frames'] += 1
        window = grouped[window_index(cameras[i].timestamp - origin)]
        window['inspected'] += 1
        try:
            view = build_view(raw, cameras[i], segments, counts, allow_unmasked)
            views.append(view)
            indices.append(i)
            window['usable'] += 1
        except EvidenceError as exc:
            issues[str(exc)] += 1
    counts['usable_frames'] = len(views)
    counts['masked_usable_frames'] = sum(v.masked for v in views)
    counts['unmasked_usable_frames'] = len(views) - counts['masked_usable_frames']
    rows, coverage = measure(cameras, indices, views, origin)
    counts.update(coverage)
    for mode, pairs in rows.items():
        for pair in pairs:
            grouped[window_index(pair['b_s'])][mode].append(pair)
    windows = []
    for k in sorted(grouped):
        pairs = grouped[k]['revisit']
        refs = [p['a_s'] for p in pairs]
        group = grouped[k]
        windows.append({'start_s': k * WINDOW, 'end_s': (k + 1) * WINDOW,
                        'timed_poses': group['poses'], 'inspected_frames': group['inspected'],
                        'usable_frames': group['usable'],
                        'reference_span_s': [min(refs), max(refs)] if refs else None,
                        **{mode: summary(group[mode]) for mode in rows}})
    return dict(diagnostics=diag, mask_policy='allow_unmasked' if allow_unmasked else 'require_mask', translation_speed=translation_speed(commit_poses), clock='diagnostics elapsed (approximate)' if offset is not None else 'first raw pose',
                raw_span_s=[round(c.timestamp-origin, 3) for c in (cameras[0], cameras[-1])] if cameras else None,
                surface_basis='saved straight walls, excluding mapped openings' if segments else 'unanchored vertical planar candidates',
                coverage=dict(counts), recorder_stats=recorder_stats, exclusions=dict(issues), windows=windows, pair_details=rows,
                baseline=summary(rows['baseline']), revisit=summary(rows['revisit']))


def difference(reports):
    if len(reports) != 2 or not all(r['baseline']['pairs'] and r['revisit']['pairs'] for r in reports):
        return None
    a, b = reports
    return {mode: round(b[mode]['median_cm'] - a[mode]['median_cm'], 3) for mode in ('baseline', 'revisit')}


def text(reports):
    def value(x):
        return 'unavailable' if x is None else f'{x:g}'

    def metric(s):
        return f"{s['median_cm']:.2f} / {s['p90_cm']:.2f} cm ({s['pairs']} pairs, {s['matched_samples']} samples)" if s['pairs'] else 'no supported pairs'

    def fit_line(f):
        shift = f.get('perpendicularShiftMeters')
        return (f"wall {f['wallID']} at {value(f.get('referenceElapsedSeconds'))}–{value(f['elapsedSeconds'])} s, "
                f"axis change {value(f.get('axisChangeDegrees'))}°, "
                f"perpendicular shift {value(100 * shift if shift is not None else None)} cm "
                f"over {value(f.get('overlapMeters'))} m of shared wall")

    for label, r in zip('AB', reports):
        d, c = r['diagnostics'], r['coverage']
        print(f"Part {label} | diagnostics {d['status']} | capture {value(d['capture_s'])} s | last log record {value(d['last_record_s'])} s | outcome {d['outcome'] or 'unknown'}")
        print(f"  Tracking: {d['ar_samples']} sampled AR frames. Intervals show first–last observations of a state.")
        for i in d['intervals']:
            print(f"    {i['start_s']:g}–{i['end_s']:g} s  {i['state']} ({i['observations']} observations)")
        for a, b in d['gaps']:
            print(f'    {a:g}–{b:g} s  unsampled gap')
        for a, b in d['unsampled_capture_edges']:
            print(f'    {a:g}–{b:g} s  capture edge without a recorded tracking state')
        if d['invalid_records']:
            print(f"    {d['invalid_records']} unreadable diagnostic records")
        if d['dropped_log_records']:
            print('    Dropped log records: ' + ', '.join(f'{k}={v}' for k, v in d['dropped_log_records'].items()))
        totals = d['terminal_tracking']
        if totals:
            print('  Terminal tracking totals across recorder polls, including polls whose log records were dropped:')
            for state in ('normal', 'limited', 'unavailable', 'unknown'):
                if state in totals:
                    print(f"    {state}: {value(totals[state].get('polls'))} polls, "
                          f"{value(totals[state].get('intervalSeconds'))} s in observed intervals")
            print(f"    {value(totals.get('relocalizingPolls'))} relocalizing polls; "
                  f"{value(totals.get('gapCount'))} gaps totaling {value(totals.get('gapSeconds'))} s; "
                  f"longest {value(totals.get('longestGapSeconds'))} s")
            if 'relocalizingIntervalSeconds' in totals:
                print(f"    {value(totals['relocalizingIntervalSeconds'])} s between adjacent relocalizing polls "
                      "(included in limited tracking).")
            if 'longestGapStartSeconds' in totals and 'longestGapSeconds' in totals:
                start = totals['longestGapStartSeconds']
                print(f"    Longest gap {start:g}–{start+totals['longestGapSeconds']:g} s.")
        fits = d['terminal_wall_fits']
        if fits or d['wall_fit_events']:
            print('  ' + WALL_FIT_SCOPE)
            if fits:
                print(f"    {value(fits.get('revisions'))} revisions across {value(fits.get('comparableFits'))} comparable fits. "
                      f"Timed events offered {value(fits.get('eventsOffered'))}, recorded {len(d['wall_fit_events'])}.")
                for peak in fits.get('strongest', []):
                    print('    Strongest retained: ' + fit_line(peak))
            for event in d['wall_fit_events']:
                print('    Timed event: ' + fit_line(event))
        pace = r['translation_speed']
        print(f"  Camera translation speed: median {value(pace['median_m_s'])} m/s, p90 {value(pace['p90_m_s'])} m/s "
              f"({pace['eligible_intervals']} intervals measured, {pace['unknown_intervals']} unknown).")
        for reason, count in pace['exclusions'].items():
            print(f"    {count} × {reason}")
        print(f"  Raw: {c['commits']} commits, {c['inspected_frames']} inspected, {c['usable_frames']} usable. {r['surface_basis']}.")
        if r['recorder_stats']:
            print('  Recorder counts: ' + ', '.join(f'{k}={v}' for k, v in r['recorder_stats'].items()))
        if 'saved_scan_declared_frames' in c and c['saved_scan_declared_frames'] != c['commits']:
            print(f"    Saved scan declared {c['saved_scan_declared_frames']} frames.")
        print('    ' + (MASK_SECONDARY if r['mask_policy'] == 'allow_unmasked' else MASK_DEFAULT))
        if c.get('masked_depth_grid_samples'):
            print(f"    Masked frames: {c['high_confidence_nonperson_in_range']}/{c['masked_depth_grid_samples']} rays passed "
                  f"confidence, range and mask gates. {c['masked_eligible_wall_samples']} passed wall filters.")
        if r['mask_policy'] == 'allow_unmasked':
            print(f"    Frames without masks: {c.get('unmasked_high_confidence_in_range', 0)}/{c.get('unmasked_depth_grid_samples', 0)} rays "
                  f"passed confidence and range gates. {c.get('unmasked_eligible_wall_samples', 0)} passed wall filters.")
        if r['raw_span_s']:
            print(f"  Raw coverage {r['raw_span_s'][0]:g}–{r['raw_span_s'][1]:g} s from {r['clock']}.")
        for issue, n in r['exclusions'].items():
            print(f'    {n} × {issue}')
        for mode in ('baseline', 'revisit'):
            print(f"  {mode.capitalize()}: {metric(r[mode])}; {c.get(mode + '_candidate_targets', 0)} candidate later frames.")
            if r['mask_policy'] == 'allow_unmasked':
                print(f"    {r[mode]['pairs_with_unmasked_endpoint']} pairs ({r[mode]['samples_with_unmasked_endpoint']} matched samples) "
                      "had at least one unmasked endpoint.")
        if c.get('long_gap_without_observed_departure_targets'):
            print(f"  {c['long_gap_without_observed_departure_targets']} later frames had only sustained views or gaps without an observed departure.")
        for w in r['windows']:
            ref = w['reference_span_s']
            reference = f"; revisit references {ref[0]:g}–{ref[1]:g} s" if ref else ''
            print(f"    {w['start_s']:g}–{w['end_s']:g} s: {w['usable_frames']} usable / {w['inspected_frames']} "
                  f"inspected / {w['timed_poses']} poses. Baseline {metric(w['baseline'])}; revisit {metric(w['revisit'])}{reference}")
        if not r['revisit']['pairs']:
            print('  Insufficient supported returns to assess multipass alignment.')
        else:
            peak = max(r['pair_details']['revisit'], key=lambda p: p['p90_cm'])
            print(f"  Largest revisit pair p90: {peak['p90_cm']:.2f} cm at {peak['b_s']:g} s "
                  f"versus {peak['a_s']:g} s ({peak['samples']} matched samples).")
    if len(reports) == 2:
        a, b = (r['translation_speed'] for r in reports)
        if a['eligible_intervals'] and b['eligible_intervals']:
            print(f"B minus A camera translation speed: median {b['median_m_s'] - a['median_m_s']:+.3f} m/s, "
                  f"p90 {b['p90_m_s'] - a['p90_m_s']:+.3f} m/s.")
        delta = difference(reports)
        if delta:
            print(f"B minus A: median revisit disagreement {delta['revisit']:+.2f} cm; baseline "
                  f"{delta['baseline']:+.2f} cm. Each part uses its own surfaces and origin.")
        else:
            print('Insufficient matched evidence for a baseline-and-revisit comparison between parts.')
    print('Values are wall-normal distances: median of pair medians / 90th percentile of pair 90th percentiles. '
          'Samples and pairs can repeat surfaces. Windows cover recorded poses; empty periods are unmeasured.')
    print(LIMITS)
    print(PACE_SCOPE)


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=(
        'Requires Python 3.8+ and NumPy. Supply a saved part containing raw/ or an extracted raw directory. '
        'Logs are discovered in the part or the original sibling ScanDiagnostics directory by scan ID. '
        'By default, requires a valid people mask and high-confidence 0.25–5 m depth at up to 48 × 36 rays/frame. '
        'Short baseline ≤2 s. Returns ≥10 s require an intervening recorded turn >50° or movement >1.2 m, '
        'same-direction views within 25°/1.2 m, overlap, and short-time support at both ends. '
        'One match per target per category, up to three candidate references tried. Windows are 30 s. '
        'Only stdout is written. Example: python scripts/compare-scan-passes.py QUICK_PART SLOW_PART'))
    parser.add_argument('parts', type=Path, nargs='+', metavar='PART', help='one or two independently analyzed local scan parts')
    parser.add_argument('--diagnostics-a', '--diagnostics', type=Path, help='explicit NDJSON for the first part')
    parser.add_argument('--diagnostics-b', type=Path, help='explicit NDJSON for the second part')
    parser.add_argument('--max-frames', type=int, default=1800, help='inspect up to this many depth commits per part (default 1800), sampling adjacent triplets across longer recordings')
    parser.add_argument('--allow-unmasked', action='store_true', help=MASK_SECONDARY)
    parser.add_argument('--json', action='store_true', help='include per-pair elapsed times, sample counts and residuals as JSON')
    args = parser.parse_args()
    if np is None:
        parser.error('NumPy is required. Install with python -m pip install numpy')
    if len(args.parts) > 2 or (len(args.parts) == 1 and args.diagnostics_b) or args.max_frames < 6:
        parser.error('supply one or two parts, --diagnostics-b only for two parts, and --max-frames >= 6')
    try:
        reports = [analyze(p, log, args.max_frames, args.allow_unmasked) for p, log in zip(args.parts, (args.diagnostics_a, args.diagnostics_b))]
    except (ValueError, OSError) as exc:
        parser.exit(2, f'Cannot analyze archive: {exc}\n')
    if args.json:
        result = {'parts': reports, 'metrics': 'wall-normal cm; median of pair medians and p90 of pair p90s',
                  'interpretation': LIMITS, 'wall_fit_interpretation': WALL_FIT_SCOPE,
                  'translation_speed_interpretation': PACE_SCOPE, 'mask_interpretation': MASK_SECONDARY if args.allow_unmasked else MASK_DEFAULT,
                  'sampling': {'frame_limit_per_part': args.max_frames, 'window_s': WINDOW,
                               'baseline_max_s': SHORT, 'revisit_min_s': REVISIT,
                               'depth_association_gate_m': MAX_DEPTH_DIFF, 'local_support_m': STABLE}}
        if len(reports) == 2:
            result['difference_b_minus_a_median_cm'] = difference(reports)
            a, b = (r['translation_speed'] for r in reports)
            result['difference_b_minus_a_translation_speed_m_s'] = (
                {k: round(b[k] - a[k], 3) for k in ('median_m_s', 'p90_m_s')} if a['eligible_intervals'] and b['eligible_intervals'] else None)
        print(json.dumps(result, indent=2, allow_nan=False))
    else:
        text(reports)


if __name__ == '__main__':
    main()
