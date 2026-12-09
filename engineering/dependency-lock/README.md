`./dev pstack install <reviewed full SHA>` records the pstack commit and file hashes. After an approved install, commit the lock, license, and skill tree together. CI verifies the installed tree against the lock.

## GitHub Actions pins

Read-only checks against the official upstream repositories on 2026-12-09 resolved the major tags and release tags to these same commits.

| Action | Major tag | Release | Commit |
| --- | --- | --- | --- |
| `actions/checkout` | `v4` | [v4.4.0](https://github.com/actions/checkout/releases/tag/v4.4.0) | `11d5960a326750d5838078e36cf38b85af677262` |
| `actions/setup-python` | `v5` | [v5.6.0](https://github.com/actions/setup-python/releases/tag/v5.6.0) | `a26af69be951a213d495a4c3e4e4022e16d87065` |

Verify the upstream release and commit before changing a pin. `tests/test_ci_actions.py` checks that remote GitHub Actions references use full commit SHAs.
