import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class SpecTests(unittest.TestCase):
    def test_dependency_order_and_state(self):
        units = json.loads((ROOT / 'units/index.json').read_text())
        state = json.loads((ROOT / 'units/state.json').read_text())
        seen = set()
        for u in units:
            self.assertTrue(set(u['depends_on']) <= seen)
            self.assertNotIn(u['id'], seen)
            self.assertTrue((ROOT / u['file']).is_file())
            seen.add(u['id'])
        self.assertEqual(set(state), seen)

    def test_trace_paths(self):
        trace = json.loads((ROOT / 'specs/traceability.json').read_text())
        for key, row in trace.items():
            self.assertTrue((ROOT / row['feature']).is_file(), key)
            self.assertIn('@' + key, (ROOT / row['feature']).read_text().splitlines()[0].split(), key)
            self.assertTrue(row['unit'] == 'P3' or (ROOT / 'units' / (row['unit'] + '.md')).is_file(), key)

    def test_contract_json_and_local_references(self):
        contracts = ROOT / 'specs/contracts'
        def walk(value):
            if isinstance(value, dict):
                if '$ref' in value and not value['$ref'].startswith('#'):
                    self.assertTrue((contracts / value['$ref']).is_file())
                for v in value.values():
                    walk(v)
            elif isinstance(value, list):
                for v in value:
                    walk(v)
        for path in contracts.glob('*.json'):
            walk(json.loads(path.read_text()))

    def test_synthetic_fixtures(self):
        rows = [json.loads(line) for line in (ROOT / 'evaluations/fixtures/synthetic.jsonl').read_text().splitlines()]
        self.assertEqual(len({row['id'] for row in rows}), len(rows))
        self.assertTrue(all(row['split'] in {'smoke', 'dev'} for row in rows))
