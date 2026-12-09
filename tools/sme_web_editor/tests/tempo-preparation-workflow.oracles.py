#!/usr/bin/env python3
"""Offline independent preparation ZIP/PCM oracle. No native/server execution.
Usage: python3 tempo-preparation-workflow.oracles.py REPORT_JSON NEW_OUTPUT_JSON
Reads only the report and its 32 preparation ZIPs, writes a new exclusive report.
Original identity is checked against the harness's prelaunch source declarations;
this does not independently authenticate those declarations or prove ownership.
"""
import hashlib
import io
import json
from pathlib import Path
import stat
import struct
import sys
import zipfile


def sha(data):
    return hashlib.sha256(data).hexdigest()


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('Duplicate JSON key: ' + key)
        result[key] = value
    return result


def decode(raw):
    return json.loads(raw, object_pairs_hook=unique,
                      parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))


def integer(value):
    assert type(value) is int
    return value


def header(frames):
    return struct.pack('<4sI4s4sIHHIIHH4sI', b'RIFF', frames * 2 + 36,
                       b'WAVE', b'fmt ', 16, 1, 1, 48000, 96000, 2, 16,
                       b'data', frames * 2)


def pcm(raw, frames):
    assert len(raw) == 44 + frames * 2 and raw[:44] == header(frames)
    return struct.unpack('<' + str(frames) + 'h', raw[44:])


def rne(sample):
    # Exact rational sample * 32767 / 32768; no host floating-point rounding.
    q, rem = divmod(abs(sample) * 32767, 32768)
    q += rem > 16384 or (rem == 16384 and q % 2 == 1)
    return -q if sample < 0 else q


def f32(samples):
    return b''.join(struct.pack('<f', sample / 32768) for sample in samples)


MEMBERS = {'inputs/request.json', 'inputs/original.wav', 'prepared/prepared.wav',
           'prepared/manifest.json', 'receipt.json', 'README.txt'}
REQUEST_KEYS = {'schema', 'profile', 'filename', 'license', 'original_bytes',
                'original_sha256', 'start_frame_48k', 'channel_policy',
                'quantization', 'acknowledged', 'bpm'}


def verify(record, source, pin):
    bpm, index = integer(record['bpm']), integer(record['index'])
    assert bpm in (128, 150) and 0 <= index < 16
    # 4 bars * 4 beats * 60 seconds * 48000 samples / BPM, exactly integral.
    frames, remainder = divmod(4 * 4 * 60 * 48000, bpm)
    assert remainder == 0 and frames == {128: 360000, 150: 307200}[bpm]
    start = {128: 12000, 150: 48000}[bpm]
    package = Path(record['downloads']['package'])
    assert package.is_file() and not package.is_symlink()
    assert package.stat().st_size <= 18 * 1024 * 1024
    raw_zip = package.read_bytes()
    with zipfile.ZipFile(io.BytesIO(raw_zip)) as archive:
        infos = archive.infolist()
        assert len(infos) == 6 and {i.filename for i in infos} == MEMBERS
        assert len({i.filename for i in infos}) == len(infos)
        for info in infos:
            mode = info.external_attr >> 16
            assert not info.is_dir() and not (info.external_attr & 0x10)
            assert stat.S_IFMT(mode) in (0, stat.S_IFREG), (info.filename, mode)
            assert info.compress_type == zipfile.ZIP_STORED
            assert info.flag_bits & (1 | 64) == 0
            assert info.file_size == info.compress_size <= 18 * 1024 * 1024
        assert sum(i.file_size for i in infos) <= 18 * 1024 * 1024
        assert archive.testzip() is None
        files = {name: archive.read(name) for name in MEMBERS}
    request_bytes, original = files['inputs/request.json'], files['inputs/original.wav']
    prepared, manifest_bytes = files['prepared/prepared.wav'], files['prepared/manifest.json']
    request, manifest, receipt = map(decode, [request_bytes, manifest_bytes, files['receipt.json']])
    assert set(request) == REQUEST_KEYS and request == record['request']
    assert request['schema'] == 'bugu.sme.wav-preparation-request/constant-tempo-v1'
    assert request['profile'] == 'mono48k-four-bar-constant-tempo/v1'
    assert integer(request['bpm']) == bpm and integer(request['start_frame_48k']) == start
    assert request['channel_policy'] == 'mono_or_stereo_mean/v1'
    assert request['quantization'] == 'pcm16_symmetric32767_rne/v1'
    assert request['acknowledged'] is True
    assert request['filename'] == Path(source['originalPath']).name
    assert request['license'] == source['license'] and bool(request['license'].strip())
    assert sha(original) == request['original_sha256'] == record['originalSha256'] == source['originalSha256']
    assert len(original) == integer(request['original_bytes']) == source['originalBytes']
    original_pcm = pcm(original, 384000)
    assert start + frames <= len(original_pcm)
    expected_pcm = tuple(rne(sample) for sample in original_pcm[start:start + frames])
    actual_pcm = pcm(prepared, frames)
    assert actual_pcm == expected_pcm, (bpm, index, 'Sample-for-sample integer RNE mismatch')
    assert sha(prepared) == record['expectedSha256'] == source['sha256']
    assert len(prepared) == source['bytes'] and record['samplesCompared'] == frames
    assert set(manifest) == {'schema', 'profile', 'request_sha256', 'request_bytes', 'request', 'original', 'normalized', 'selection', 'prepared', 'scope'}
    assert manifest['schema'] == 'bugu.sme.wav-preparation-manifest/constant-tempo-v1'
    assert manifest['profile'] == request['profile'] and manifest['request'] == request
    assert manifest['request_sha256'] == sha(request_bytes) and manifest['request_bytes'] == len(request_bytes)
    o, n, s, p = (manifest[k] for k in ('original', 'normalized', 'selection', 'prepared'))
    assert o['sha256'] == sha(original) and o['bytes'] == len(original)
    assert o['filename'] == request['filename'] and o['license'] == request['license']
    assert o['rights_verified'] is False and o['container'] == 'riff-wave-le'
    assert o['encoding'] == 'pcm_integer' and o['bits_per_sample'] == o['valid_bits_per_sample'] == 16
    assert o['sample_rate_hz'] == 48000 and o['channels'] == 1 and o['channel_mask'] == 4
    assert o['frames'] == 384000 and o['fact_present'] is False
    assert o['metadata_policy'] == 'fmt_data_optional_exact_fact_only/v1'
    assert n['sample_rate_hz'] == 48000 and n['channels'] == 1 and n['channel_mask'] == 4
    assert n['frames'] == n['samples'] == 384000 and n['src_bypass'] is True
    assert n['interleaved_f32le_sha256'] == sha(f32(original_pcm))
    assert n['src_algorithm'] == 'SBC1' and n['src_algorithm_id'] == 1396851505 and n['src_version'] == 1
    assert s['start_frame'] == start and s['end_frame'] == start + frames and s['frames'] == frames
    assert s['excluded_prefix'] == dict(start_frame=0, end_frame=start, frames=start)
    assert s['excluded_suffix'] == dict(start_frame=start + frames, end_frame=384000, frames=384000-start-frames)
    assert s['channel_operation'] == 'mono_copy_f32/v1'
    assert s['mono_f32le_sha256'] == sha(f32(original_pcm[start:start + frames]))
    assert p['filename'] == 'prepared.wav' and p['container'] == 'canonical_riff_wave_pcm16/v1'
    assert p['sha256'] == sha(prepared) and p['bytes'] == len(prepared)
    assert p['frames'] == frames and p['sample_rate_hz'] == 48000 and p['channels'] == 1 and p['channel_mask'] == 4
    assert p['bits_per_sample'] == 16 and p['pcm16le_bytes'] == frames * 2
    assert p['pcm16le_sha256'] == sha(prepared[44:]) and p['decoded_f32le_sha256'] == sha(f32(actual_pcm))
    assert p['quantization'] == request['quantization']
    assert manifest['scope'] == dict(lossless=False, original_retained_separately=True,
        preparation_provenance='separate_package_not_project_portable_zip', musical_quality_gates_passed=False,
        clipping=False, gain=False, dither=False, padding=False, automatic_silence_trim=False)
    assert receipt['schema'] == 'bugu.sme.wav-preparation-receipt/v1'
    assert receipt['operationId'] == record['operationId'] and receipt['toolSha256'] == pin
    for key, data in [('request', request_bytes), ('original', original), ('prepared', prepared), ('manifest', manifest_bytes)]:
        assert receipt[key + 'Sha256'] == sha(data)
        if key != 'request':
            assert receipt[key + 'Bytes'] == len(data)
    readme = files['README.txt'].decode('utf-8')
    assert 'not a portable project' in readme and 'eight-second selection' not in readme
    assert f'{bpm} BPM ({frames} frames; profile {request["profile"]})' in readme
    assert 'No BPM detection or time stretching is applied.' in readme
    return dict(bpm=bpm, index=index, package=str(package), packageSha256=sha(raw_zip),
                exactMembersAndCrc=True, originalSha256=sha(original), preparedSha256=sha(prepared),
                exactIntegerRneSamples=frames, sourceLicenseRetained=True)


def main():
    if not __debug__:
        raise RuntimeError('Do not use Python optimization: assertions are required')
    assert len(sys.argv) == 3, __doc__
    report_path, output = map(lambda p: Path(p).resolve(), sys.argv[1:])
    # Reserve output before any work; never overwrite evidence from an earlier run.
    with output.open('x', encoding='utf-8') as target:
        checks = []
        result = dict(status='failed', checks=checks, nativeInvocations=0,
                      musicalQualityClaimed=False, runtimeRenderVerified=False,
                      browserExecution=False, deviceAudioOrListeningClaimed=False)
        try:
            raw_report = report_path.read_bytes()
            report = decode(raw_report)
            result['reportSha256'] = sha(raw_report)
            assert report['status'] == 'passed' and report['productionNativeInvocations'] == 92
            records = report['preparations']
            assert len(records) == 32
            assert {(r['bpm'], r['index']) for r in records} == {(b, i) for b in (128, 150) for i in range(16)}
            assert len({r['operationId'] for r in records}) == 32
            assert len({str(Path(r['downloads']['package']).resolve()) for r in records}) == 32
            selections = {s['bpm']: s for s in report['intentions']['selections']}
            assert set(selections) == {128, 150}
            for record in records:
                sources = selections[record['bpm']]['sources']
                assert len(sources) == 16
                checks.append(verify(record, sources[record['index']], report['pins']['prepareWavV1']['sha256']))
            result.update(status='passed', preparationZipCount=32,
                          exactIntegerRneSamples=sum(c['exactIntegerRneSamples'] for c in checks),
                          originalIdentityBoundary='Original bytes match prelaunch source hashes carried by the report; no independent rights authentication')
        except BaseException as error:
            result['error'] = repr(error)
            raise
        finally:
            json.dump(result, target, indent=2)
            target.write('\n')
    print(json.dumps({'status': 'passed', 'preparationZipCount': 32,
                      'exactIntegerRneSamples': result['exactIntegerRneSamples'], 'output': str(output)}))


if __name__ == '__main__':
    main()
