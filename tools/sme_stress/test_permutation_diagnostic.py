"""Bounded synthetic parser negatives; no compiler or target workload."""
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('permutation_checker_tests', Path(__file__).with_name('run_permutation_diagnostic.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class PermutationDiagnosticTests(unittest.TestCase):
    def test_quantiles_signed_zero_and_rank(self):
        self.assertEqual(m.quantiles([-3, 0, 1, 4])['median'], 0.5)
        self.assertEqual(m.quantiles([0] * 4096)['max'], 0)
        self.assertEqual(m.quantiles(list(range(4096)))['p99'], 4055)

    def test_top_five_stable_ties_and_signed_gap(self):
        rows = m.top_five([3] * 7, [4] * 7)
        self.assertEqual([r['index'] for r in rows], list(range(5)))
        self.assertEqual([r['signed_wall_minus_cpu_ns'] for r in rows], [-1] * 5)

    def test_json_duplicates_and_nonfinite(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'report.json'
            for raw in ('{"x":1,"x":2}', '{"x":NaN}', '{"x":Infinity}'):
                path.write_text(raw)
                with self.assertRaises(ValueError):
                    m.read_json(path)

    def test_external_identity_and_fixed_order(self):
        for cell, variant in zip('ABCD', ('baseline', 'candidate', 'baseline', 'candidate')):
            self.assertEqual(m.bind_identity('a'*64, variant, 'b'*64, cell, 'timing')['cell'], cell)
        for args in (('x'*64, 'baseline', 'b'*64, 'A', 'timing'),
                     ('a'*64, 'candidate', 'b'*64, 'A', 'timing'),
                     ('a'*64, 'baseline', None, None, 'equivalence'),
                     ('a'*64, 'baseline', 'b'*64, 'A', 'equivalence')):
            with self.assertRaises(ValueError):
                m.bind_identity(*args)

    def test_inventory_extra_missing_symlink_and_cap(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / 'wire'
            path.write_bytes(b'1234')
            self.assertEqual(m.inventory(root, {'wire': 4})['wire']['bytes'], 4)
            for cap in (0, 3):
                with self.assertRaises(ValueError):
                    m.inventory(root, {'wire': cap})
            extra = root / 'extra'
            extra.write_bytes(b'')
            with self.assertRaises(ValueError):
                m.inventory(root, {'wire': 4})
            extra.unlink()
            path.unlink()
            with self.assertRaises(ValueError):
                m.inventory(root, {'wire': 4})
            path.symlink_to('/dev/null')
            with self.assertRaises(ValueError):
                m.inventory(root, {'wire': 4})

    def fixture(self, directory, mode='equivalence'):
        directory.mkdir(parents=True, exist_ok=True)
        cases = [m.case_fact(i) for i in range(m.CASE_COUNT)] if mode == 'equivalence' else []
        report = dict(schema_version=1, status='complete', mode=mode, case_count=len(cases), cases=cases,
                      pattern_bits=m.PATTERNS, cartesian_pairs=324, record_bytes=m.RECORD_BYTES,
                      equivalence_header_bytes=64, warmup_iterations=0, measured_iterations=0,
                      callback_count=0, rendered_frames=0, pending_len=0, input_sha256=None, output_sha256=None,
                      allocator_budget_bytes=m.ALLOCATION_BUDGET, peak_allocator_bytes=32*1024*1024,
                      cleanup_live_bytes=0, workers=0, pending_start=0, cleanup_render_calls=2 if mode=='equivalence' else 0,
                      quantum_frames=1024 if mode=='equivalence' else 256, clock_resolution='not_measured',
                      clock_wall='linux_CLOCK_MONOTONIC' if mode=='timing' else None,
                      clock_cpu='linux_CLOCK_THREAD_CPUTIME_ID' if mode=='timing' else None,
                      units='ns' if mode=='timing' else 'u32_bits',
                      observation_order='wall_start CPU_start call CPU_end wall_end' if mode=='timing' else None,
                      timing_wire='4096 interleaved u64LE wall_ns,cpu_ns; no calibration subtraction', files=[])
        if mode == 'equivalence':
            name = 'equivalence.bin'
            raw = bytearray(m.EQUIVALENCE_BYTES)
            struct.pack_into('<8sIIQ6I', raw, 0, b'PERMEQ01', 1, m.CASE_COUNT, m.RECORD_BYTES,
                             m.OUTPUT_SAMPLES, m.SCRATCH_SAMPLES, m.PENDING_SAMPLES, 64, 8, m.SOURCE_SAMPLES)
            source = b''.join(struct.pack('<f', (i % 31 - 15)/32.0) for i in range(m.SOURCE_SAMPLES))
            for fact in cases:
                i = fact['id']; at = 64 + i*m.RECORD_BYTES
                values = [fact[k] for k in ('id','frames','input_channels','output_channels','alias','supply','permutation_count')]
                values += [0] + [fact[k] for k in ('callback_count','rendered_frames','pending_start','pending_len')]
                struct.pack_into('<8I4Q', raw, at, *values)
                start = at + 64
                for index in (0, m.OUTPUT_SAMPLES-1):
                    struct.pack_into('<I', raw, start + 4*index, 0x4e123456)
                start += m.OUTPUT_SAMPLES*4
                for index in (0,1,m.SCRATCH_SAMPLES-2,m.SCRATCH_SAMPLES-1):
                    struct.pack_into('<I', raw, start + 4*index, 0x4d654321)
                pending = start + 4*m.SCRATCH_SAMPLES
                if fact['supply'] == 0:
                    raw[pending:pending+4*m.PENDING_SAMPLES] = m.pending_input(fact)
                mapping = start + 4*(m.SCRATCH_SAMPLES+m.PENDING_SAMPLES+64)
                raw[mapping:mapping+8] = m.expected_mapping(i, fact)
                raw[mapping+8:mapping+8+len(source)] = source
        else:
            name = 'timing.bin'; raw = struct.pack('<QQ', 0, 1)*4096
            pcm = b''.join(struct.pack('<f',(i%31-15)/32.0) for i in range(512))
            report.update(warmup_iterations=128, measured_iterations=4096, callback_count=4224,
                          input_sha256=hashlib.sha256(pcm).hexdigest(),
                          output_sha256=hashlib.sha256(pcm*4224).hexdigest())
        (directory/name).write_bytes(raw)
        self.save(directory, report)
        return report

    def save(self, directory, report):
        name = 'equivalence.bin' if report['mode']=='equivalence' else 'timing.bin'
        path = directory/name
        report['files']=[dict(path=name, bytes=path.stat().st_size, sha256=m.digest(path))]
        (directory/'report.json').write_text(json.dumps(report))

    def validate(self, directory, mode='equivalence'):
        return m.validate_artifacts(directory, mode, 'a'*64, 'baseline',
                                    cell='A' if mode=='timing' else None, elf_sha256='b'*64)

    def test_complete_semantic_fixture_and_equality(self):
        with tempfile.TemporaryDirectory() as temp:
            a,b=Path(temp)/'a',Path(temp)/'b'
            self.fixture(a); report=self.fixture(b)
            report['peak_allocator_bytes'] += 1; self.save(b,report)
            self.assertEqual(self.validate(a)['case_count'],42)
            self.assertEqual(m.compare_semantics(a,b)['status'],'bit_exact_equivalence')

    def test_semantic_differing_uninterpreted_pcm_bits_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            a,b=Path(temp)/'a',Path(temp)/'b'
            self.fixture(a); report=self.fixture(b)
            path=b/'equivalence.bin'; raw=bytearray(path.read_bytes()); raw[64+64+8] ^= 1
            path.write_bytes(raw); self.save(b,report)
            with self.assertRaises(ValueError): m.compare_semantics(a,b)

    def test_all_header_fields_and_reserved(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root); path=root/'equivalence.bin'; original=path.read_bytes()
            for offset in (0,8,12,16,24,28,32,36,40,44,48,63):
                raw=bytearray(original); raw[offset]^=1; path.write_bytes(raw); self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root)

    def test_case_id_dimensions_alias_supply_and_mutation(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root)
            for key in ('id','frames','input_channels','output_channels','alias','supply','permutation_count','swapped','dynamic','permutation_count_one'):
                old=report['cases'][0][key]
                report['cases'][0][key] = not old if type(old) is bool else old+1
                self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root)
                report['cases'][0][key]=old

    def test_case_wire_state_and_reserved(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root); path=root/'equivalence.bin'; original=path.read_bytes()
            for offset in (0,4,8,12,16,20,24,28,32,40,48,56):
                raw=bytearray(original); raw[64+offset]^=1; path.write_bytes(raw); self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root)

    def test_guard_mapping_source_corruption(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root); path=root/'equivalence.bin'; original=path.read_bytes()
            mapping=128+4*(m.OUTPUT_SAMPLES+m.SCRATCH_SAMPLES+m.PENDING_SAMPLES+64)
            for offset in (128,128+4*m.OUTPUT_SAMPLES,128+4*(m.OUTPUT_SAMPLES+m.SCRATCH_SAMPLES),mapping,mapping+8):
                raw=bytearray(original); raw[offset]^=1; path.write_bytes(raw); self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root)

    def test_exact_lengths_hash_and_count(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root); path=root/'equivalence.bin'; original=path.read_bytes()
            for raw in (original[:-1],original+b'\0'):
                path.write_bytes(raw); self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root)
            path.write_bytes(original); self.save(root,report)
            report['files'][0]['sha256']='0'*64
            (root/'report.json').write_text(json.dumps(report))
            with self.assertRaises(ValueError): self.validate(root)

    def test_lifecycle_budget_workers_and_types(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root)
            for key,value in (('cleanup_live_bytes',1),('workers',1),('peak_allocator_bytes',m.ALLOCATION_BUDGET+1),
                              ('peak_allocator_bytes',0),('allocator_budget_bytes',1),('schema_version',True)):
                old=report[key]; report[key]=value; self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root)
                report[key]=old

    def test_report_malformed_schema(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root)
            for malformed in (None,[],1,'wrong',dict(report,unexpected=True)):
                (root/'report.json').write_text(json.dumps(malformed))
                with self.assertRaises(ValueError): self.validate(root)

    def test_timing_zero_cpu_or_wall_signed_negative(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root,'timing')
            result=self.validate(root,'timing')
            self.assertEqual(result['signed_wall_minus_cpu_ns']['median'],-1)
            (root/'timing.bin').write_bytes(bytes(4096*16)); self.save(root,report)
            self.assertEqual(self.validate(root,'timing')['cpu_ns']['max'],0)

    def test_timing_counts_and_digest(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root,'timing')
            for key,value in (('warmup_iterations',127),('measured_iterations',4095),('callback_count',4096),
                              ('rendered_frames',256),('pending_len',2),('clock_wall','wrong'),('clock_cpu','wrong'),('units','us'),('input_sha256','0'*64),('output_sha256','0'*64)):
                old=report[key]; report[key]=value; self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root,'timing')
                report[key]=old

    def test_timing_wire_truncated_extended(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root,'timing'); path=root/'timing.bin'; original=path.read_bytes()
            for raw in (original[:-1],original+b'\0'):
                path.write_bytes(raw); self.save(root,report)
                with self.assertRaises(ValueError): self.validate(root,'timing')

    def cells(self):
        cells=[]
        for name,variant in zip('ABCD',('baseline','candidate','baseline','candidate')):
            cells.append(dict(mode='timing',cell=name,variant=variant,source_sha256=('a' if variant=='baseline' else 'c')*64,
                              elf_sha256=('b' if variant=='baseline' else 'd')*64,input_sha256='e'*64,output_sha256='f'*64,
                              wall_ns=m.quantiles([0]*4096),cpu_ns=m.quantiles([1]*4096)))
        return cells

    def test_summary_fixed_cells_and_no_zero_ratio_fabrication(self):
        result=m.summarize_cells(self.cells())
        self.assertIsNone(result['comparisons']['B_over_A']['wall_ns']['median'])
        self.assertFalse(result['cross_process_sample_pairing'])
        self.assertEqual(result['timing_acceptance'],'not_evaluated')

    def test_summary_wrong_identity_order_or_workload(self):
        for index,key,value in ((1,'cell','A'),(2,'source_sha256','c'*64),(3,'elf_sha256','b'*64),
                                (1,'input_sha256','a'*64),(3,'output_sha256','b'*64)):
            cells=self.cells(); cells[index][key]=value
            with self.assertRaises(ValueError): m.summarize_cells(cells)

    def test_semantic_case_count_and_type_bool_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); report=self.fixture(root)
            report['cases'][0]['id']=False; self.save(root,report)
            with self.assertRaises(ValueError): self.validate(root)
            report['cases'][0]['id']=0; report['pattern_bits'] = list(m.PATTERNS); report['pattern_bits'][0] = False
            self.save(root,report)
            with self.assertRaises(ValueError): self.validate(root)
            report['pattern_bits'] = list(m.PATTERNS); report['cases'].pop(); self.save(root,report)
            with self.assertRaises(ValueError): self.validate(root)


if __name__ == '__main__':
    unittest.main()
