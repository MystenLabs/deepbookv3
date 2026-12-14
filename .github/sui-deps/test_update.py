import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import update

OLD = 'a' * 40
NEW = 'b' * 40
SDK = 'c' * 40


class UpdateTests(unittest.TestCase):
    def test_branch_lock_is_the_actual_pin(self):
        lock = f'''version = 4
[[package]]
name = "sui-types"
version = "0.1.0"
source = "git+{update.SUI}?branch=testnet#{OLD}"
[[package]]
name = "sui-sdk-types"
version = "0.1.0"
source = "git+{update.SDK}?rev={SDK}#{SDK}"
'''
        self.assertEqual(update.locked_revisions(lock), [OLD])

    def test_rewrite_keeps_features_and_unrelated_pins(self):
        original = f'''[workspace.dependencies]
sui-types = {{ git = "{update.SUI}", branch = "testnet", features = ["test-utils"] }}
sdk-alias = {{ package = "sui-sdk-types", git = "{update.SDK}", rev = "{OLD}" }}
other = {{ git = "https://example.com/other", rev = "{OLD}" }}
'''
        result = update.rewrite(original, NEW, SDK)
        self.assertIn(f'rev = "{NEW}", features = ["test-utils"]', result)
        self.assertIn(f'git = "{update.SDK}", rev = "{SDK}"', result)
        self.assertIn(f'git = "https://example.com/other", rev = "{OLD}"', result)
        self.assertNotIn('branch =', result)

    def test_refuses_unhandled_multiline_dependency(self):
        with self.assertRaisesRegex(ValueError, 'Unsupported'):
            update.rewrite(f'[dependencies.sui-types]\ngit = "{update.SUI}"\nrev = "{OLD}"\n', NEW, SDK)

    def test_refuses_selector_syntax_it_cannot_rewrite(self):
        with self.assertRaisesRegex(ValueError, "selector syntax"):
            update.rewrite(f"[dependencies]\nsui-types = {{ git = '{update.SUI}', branch = 'testnet' }}\n", NEW, SDK)

    def test_tag_and_target_specific_dependency(self):
        text = f'''[target.'cfg(unix)'.dependencies]
sui-types = {{ git = "{update.SUI}", tag = "mainnet-v1" }}
'''
        self.assertIn(f'rev = "{NEW}"', update.rewrite(text, NEW, SDK))

    def test_matches_repository_url_spelling_variants(self):
        text = f'[dependencies]\nsui-sdk-types = {{ git = "https://github.com/mystenlabs/sui-rust-sdk", rev = "{OLD}" }}\n'
        self.assertIn(f'rev = "{SDK}"', update.rewrite(text, NEW, SDK))

    def test_no_automatic_mainnet_downgrade(self):
        self.assertEqual(update.decision(['behind', 'identical']), 'covered')
        with self.assertRaisesRegex(ValueError, 'downgrade'):
            update.decision(['behind', 'ahead'])

    def test_new_or_divergent_release_gets_candidate(self):
        self.assertEqual(update.decision(['ahead', 'identical']), 'candidate')
        self.assertEqual(update.decision(['diverged']), 'candidate')

    def test_unknown_compare_status_fails_closed(self):
        with self.assertRaises(ValueError):
            update.decision(['unknown'])

    def test_format_change_compares_the_surface(self):
        # Triage info only, never a skip: unchanged surfaces still propose
        # (Sui 9b79eb3 broke decoding outside every digested file).
        self.assertTrue(update.format_change({NEW: 'fmt-b', OLD: 'fmt-a'}, NEW))
        self.assertFalse(update.format_change({NEW: 'fmt-a', OLD: 'fmt-a'}, NEW))
        self.assertTrue(update.format_change({NEW: None, OLD: 'fmt-a'}, NEW))
        self.assertTrue(update.format_change({NEW: 'fmt-b', OLD: None}, NEW))

    def test_wire_format_digests_every_surface_file_and_fails_open(self):
        import hashlib
        # The snapshot alone misses signature schemes (Sui 9b8a5ae), so the
        # surface must include the signature dispatch and flag-byte files.
        self.assertIn("crates/sui-types/src/signature.rs", update.FORMAT_FILES)
        self.assertIn("crates/sui-types/src/crypto.rs", update.FORMAT_FILES)
        bodies = [b"snapshot", b"signature dispatch", b"flag enum"]
        expected = hashlib.sha256(b"\x00".join(bodies) + b"\x00").hexdigest()
        with patch.object(update.urllib.request, 'urlopen', side_effect=[io.BytesIO(b) for b in bodies]):
            self.assertEqual(update.wire_format(OLD), expected)
        with patch.object(update.urllib.request, 'urlopen',
                          side_effect=[io.BytesIO(bodies[0]), update.urllib.error.URLError('gone')]):
            self.assertIsNone(update.wire_format(OLD))

    def test_only_a_strictly_older_head_is_a_downgrade(self):
        self.assertTrue(update.downgrade({NEW: 145, OLD: 146}, NEW))
        self.assertFalse(update.downgrade({NEW: 146, OLD: 146}, NEW))
        self.assertFalse(update.downgrade({NEW: 147, OLD: 146}, NEW))
        self.assertFalse(update.downgrade({NEW: None, OLD: 146}, NEW))
        self.assertFalse(update.downgrade({NEW: 145, OLD: None}, NEW))

    def test_paths_cover_the_allowlist_and_lockfiles(self):
        with patch.object(update, 'config', return_value={'workspaces': ['.', 'sub'], 'manifests': ['Cargo.toml', 'sub/Cargo.toml']}):
            self.assertEqual(update.paths(), ['Cargo.toml', 'sub/Cargo.toml', 'Cargo.lock', 'sub/Cargo.lock'])

    def test_protocol_version_parse_fails_open(self):
        page = io.BytesIO(b"mod x;\nconst MAX_PROTOCOL_VERSION: u64 = 130;\n")
        with patch.object(update.urllib.request, 'urlopen', return_value=page):
            self.assertEqual(update.protocol_version(OLD), 130)
        with patch.object(update.urllib.request, 'urlopen', side_effect=update.urllib.error.URLError('gone')):
            self.assertIsNone(update.protocol_version(OLD))
        with patch.object(update.urllib.request, 'urlopen', return_value=io.BytesIO(b"mod x;\n")):
            self.assertIsNone(update.protocol_version(OLD))

    def test_existing_pr_dedup_and_staleness(self):
        pr = {'number': 12, 'state': 'OPEN', 'body': f'<!-- sui-deps:{NEW} -->'}
        self.assertEqual(update.pr_decision([pr], NEW), 'existing')
        with self.assertRaisesRegex(ValueError, 'older release'):
            update.pr_decision([pr], SDK)
        pr['state'] = 'CLOSED'
        self.assertEqual(update.pr_decision([pr], NEW), 'previously-proposed')
        self.assertEqual(update.pr_decision([pr], SDK), 'new')

    def test_body_marks_resolution_failure_and_escapes_logs(self):
        old_dir = Path.cwd()
        with tempfile.TemporaryDirectory() as folder:
            try:
                os.chdir(folder)
                Path('candidate.json').write_text(json.dumps({
                    'network': 'testnet', 'latest': NEW, 'pins': {'.': [OLD]},
                    'sdk_rev': None, 'resolution': 'failure', 'wire_format': 'unchanged',
                    'comparisons': {OLD: 'diverged'}}))
                Path('resolution.log').write_text('</pre><script>bad</script>')
                with patch.dict(os.environ, {'TEST_RESULT': 'skipped', 'GITHUB_SERVER_URL': 'https://github.com',
                                             'GITHUB_REPOSITORY': 'example/repo', 'GITHUB_RUN_ID': '123'}), patch.object(update, 'output') as output:
                    update.body()
                    self.assertTrue(output.call_args.kwargs['title'].startswith('[validation failing]'))
                body = Path('pr-body.md').read_text()
                self.assertNotIn('Rust SDK revision', body)
                self.assertIn('histories diverge', body)
                self.assertIn('does not prove compatibility', body)
                self.assertIn('&lt;script&gt;', body)
                self.assertIn('Merging does not deploy', body)
            finally:
                os.chdir(old_dir)

    def test_repository_manifest_allowlist_covers_workspace_sui_dependencies(self):
        root = Path(update.__file__).resolve().parents[2]
        cfg = update.config()
        for workspace in cfg['workspaces']:
            workspace_root = root / workspace
            members = update.tomllib.loads((workspace_root / 'Cargo.toml').read_text())['workspace']['members']
            candidates = [workspace_root / 'Cargo.toml'] + [workspace_root / p / 'Cargo.toml' for p in members]
            for manifest in candidates:
                if list(update.dependencies(update.tomllib.loads(manifest.read_text()))):
                    self.assertIn(str(manifest.relative_to(root)), cfg['manifests'])
                    update.rewrite(manifest.read_text(), NEW, SDK)
            update.locked_revisions((workspace_root / 'Cargo.lock').read_text())

class PrepareTests(unittest.TestCase):
    def test_diverged_older_release_is_not_proposed(self):
        # A testnet pin at 146 with a diverged mainnet head at 145 must not
        # draft: it would move the workspace back to an older Sui.
        old_dir = Path.cwd()
        with tempfile.TemporaryDirectory() as folder:
            try:
                os.chdir(folder)
                Path('Cargo.lock').write_text(f'[[package]]\nname = "sui-types"\nversion = "0.1.0"\nsource = "git+{update.SUI}?branch=testnet#{OLD}"\n')
                def remote(*args):
                    if args[:2] == ('git', 'ls-remote'):
                        return NEW + '\trefs/heads/mainnet'
                    if args[:2] == ('git', 'rev-parse'):
                        return OLD
                    if args[:2] == ('gh', 'api'):
                        return '{"status":"diverged"}'
                    raise AssertionError(args)  # in particular, no gh pr list
                with patch.object(update, 'config', return_value={'workspaces': ['.'], 'manifests': ['Cargo.toml']}), \
                     patch.object(update, 'protocol_version', side_effect=lambda sha: {NEW: 145, OLD: 146}[sha]), \
                     patch.object(update, 'run', side_effect=remote):
                    update.prepare('mainnet')
                self.assertFalse(Path('candidate.json').exists())
            finally:
                os.chdir(old_dir)

    def test_failed_resolution_still_produces_candidate_artifact(self):
        old_dir = Path.cwd()
        with tempfile.TemporaryDirectory() as folder:
            try:
                os.chdir(folder)
                Path('Cargo.toml').write_text(f'[dependencies]\nsui-types = {{ git = "{update.SUI}", branch = "testnet" }}\n')
                Path('Cargo.lock').write_text(f'[[package]]\nname = "sui-types"\nversion = "0.1.0"\nsource = "git+{update.SUI}?branch=testnet#{OLD}"\n')
                def remote(*args):
                    if args[:2] == ('git', 'ls-remote'):
                        return NEW + '\trefs/heads/testnet'
                    if args[:2] == ('git', 'rev-parse'):
                        return OLD
                    if args[:2] == ('gh', 'api'):
                        return '{"status":"ahead"}'
                    if args[:3] == ('gh', 'pr', 'list'):
                        return '[]'
                    raise AssertionError(args)
                with patch.object(update, 'config', return_value={'workspaces':['.'], 'manifests':['Cargo.toml']}), \
                     patch.object(update, 'wire_format', return_value='fmt-same'), \
                     patch.object(update, 'protocol_version', side_effect=lambda sha: {NEW: 131, OLD: 130}[sha]), \
                     patch.object(update, 'run', side_effect=remote), \
                     patch.object(update.urllib.request, 'urlopen',
                                  side_effect=AssertionError('fetched the upstream manifest without an SDK dependency')), \
                     patch.object(update.subprocess, 'run', return_value=update.subprocess.CompletedProcess([], 1)), \
                     patch.dict(os.environ, {'GITHUB_OUTPUT': str(Path(folder)/'outputs')}):
                    update.prepare('testnet')
                self.assertIn('changed=true', Path('outputs').read_text())
                candidate = json.loads(Path('candidate.json').read_text())
                self.assertEqual(candidate['resolution'], 'failure')
                self.assertIsNone(candidate['sdk_rev'])
                # An unchanged wire-format surface must never suppress the draft.
                self.assertEqual(candidate['wire_format'], 'unchanged')
                self.assertIn(NEW, Path('Cargo.toml').read_text())
                self.assertIn(OLD, Path('Cargo.lock').read_text())
            finally:
                os.chdir(old_dir)


if __name__ == '__main__':
    unittest.main()
