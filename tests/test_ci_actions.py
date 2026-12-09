import unittest
from pathlib import Path

import yaml


WORKFLOWS = Path(__file__).resolve().parents[1] / '.github/workflows'


class CIActionTests(unittest.TestCase):
    def test_remote_workflow_dependencies_use_full_commit_shas(self):
        for path in sorted((*WORKFLOWS.glob('*.yml'), *WORKFLOWS.glob('*.yaml'))):
            workflow = yaml.safe_load(path.read_text(encoding='utf-8'))
            for job in workflow['jobs'].values():
                for step in (job, *job.get('steps', ())):
                    reference = step.get('uses')
                    if reference is None or reference.startswith(('./', 'docker://')):
                        continue
                    with self.subTest(workflow=path.name, reference=reference):
                        self.assertRegex(reference, r'\A[^@]+@[0-9a-f]{40}\Z')
