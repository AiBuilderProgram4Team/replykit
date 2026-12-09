import json
import unittest
from pathlib import Path

from starter.contracts import check_contracts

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

    def test_full_product_evidence_links_to_existing_artifacts(self):
        trace = json.loads((ROOT / 'specs/traceability.json').read_text())
        for requirement, entry in trace.items():
            if not requirement.startswith('FR-FULL-'):
                continue
            evidence = f"evidence/{entry['unit']}.md"
            if entry.get('evidence') is not None or (ROOT / evidence).is_file():
                self.assertEqual(entry.get('evidence'), evidence, requirement)
                self.assertTrue((ROOT / evidence).is_file(), requirement)
            for contract in entry.get('contracts', []):
                self.assertTrue((ROOT / 'specs/contracts' / contract).is_file(), (requirement, contract))

    def test_contract_json_and_local_references(self):
        check_contracts(ROOT / 'specs/contracts')

    def test_synthetic_fixtures(self):
        rows = [json.loads(line) for line in (ROOT / 'evaluations/fixtures/synthetic.jsonl').read_text().splitlines()]
        self.assertEqual(len({row['id'] for row in rows}), len(rows))
        self.assertTrue(all(row['split'] in {'smoke', 'dev'} for row in rows))
