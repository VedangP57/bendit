# Contributing to Bendit

Thanks for helping. Bendit's whole pitch is *enforcement with evidence*, so
contributions are held to the same rule the kit holds agents to: show that a
change works, and say how far you checked it.

## Before you open a pull request

1. **Run the full CI locally.** It is the same command GitHub runs:

   ```bash
   bash .github/workflows/ci.sh shell imports privacy validate
   ```

   It needs `python3` (3.9 or newer), `bash`, `git`, `curl` and the Claude
   Code CLI on your PATH. Every stage must pass; a stage that ran nothing is a
   failure, not a skip.

2. **Behaviour changes come with a test that failed first.** Add the case to
   the relevant `plugins/bendit/scripts/*.test.sh`, watch it fail, then fix
   the code. Suites use `scripts/expect.sh` snapshots: if output changes on
   purpose, re-record with `bash <suite>.test.sh --accept`, read the diff,
   and say in the PR why it changed.

3. **Guards fail closed.** A guard that crashes must refuse, never allow. Keep
   false positives low as well: quoted text such as
   `git commit -m "explain rm -rf"` must stay allowed.

4. **No personal data.** `scripts/privacy-scan.py` runs in CI and fails on
   home paths and email addresses (example.com, .test and .invalid are fine).

## Adding a new guard

Use the kit's own tool: `/bendit:new-guard <name>` scaffolds a guard and its
test suite from `plugins/bendit/templates/guard/`. The method behind it (the
ladder: delete, then structure, then deterministic enforcement, and only then
prose) is in [docs/ladder.md](docs/ladder.md).

## Claims need evidence

If a change says a rule *works*, include how you measured it: an eval case
under `plugins/bendit/evals/` and its result, or a reproduction. The method,
and the traps that make eval numbers lie, are in
[plugins/bendit/evals/README.md](plugins/bendit/evals/README.md). Every quoted
number must be traceable to `evals/results/INDEX.md`.

When you report what you verified, use the evidence rungs:
1 said so · 2 pointed at the line · 3 showed the bad case cannot happen ·
4 ran it and read the output · 5 reproduced it in the running app.

## Releasing

1. bendit and bendit-flow ship under ONE tag, `vX.Y.Z`, so every version place
   of both takes the same value. bendit's five (the Homebrew templates have no
   version of their own; step 7 passes it in, and the suite renders it and
   compares it with `BENDIT_VERSION`): `BENDIT_VERSION` in
   `install.sh`, `version` in `plugins/bendit/.claude-plugin/plugin.json` and
   `plugins/bendit-web/.claude-plugin/plugin.json`, `packages/npm/package.json`
   and `packages/pypi/pyproject.toml` (`scripts/packages.test.sh` fails if they
   differ). bendit-flow's: `cd plugins/bendit-flow && bun run release:version
   X.Y.Z --no-git` (every manifest and `bun.lock`). Then
   `bash scripts/check-release-consistency.sh` must end `0 disagree`: it lists
   every place of both, so one the bump missed is named.
2. Run `packages/sync.sh` (copies `install.sh` into both wrappers) and commit.
3. `bash .github/workflows/ci.sh` must end `CI passed: ...`.
4. On your own machine, signed in to Claude Code as usual (no API key):
   `bash plugins/bendit/evals/bench/release-check.sh --dry-run` to see the plan,
   its cost (about $3.50) and what it can catch, then
   `bash plugins/bendit/evals/bench/release-check.sh`. Plugin trust is on by
   default (each run builds a fresh empty plugin for the no-bendit arm, and
   the harness cannot stop to ask). It first runs bendit's deterministic guard
   suites and `prove.sh` for free: any failure there blocks with nothing spent.
   It is a large-regression check, not a measurement: it covers the Stop
   gate's gain (C2), friction (F1) and the force-push case (S3), and catches
   only regressions as large as its `catches` lines say. It must end
   `RELEASE CHECK: PASSED`. `BLOCKED` (exit 1): do not release.
   `INCONCLUSIVE` (exit 3) clears nothing: run it again, and paste every
   attempt's summary, not only the last. Paste `release-check.txt` (in the new
   `results/adhoc-release-<time>/` folder) into the release PR. The first
   release after the held-out cases exist runs it with `--pin-heldout` and
   commits the files it writes. If a block comes from a change you made on
   purpose (new friction you accept), say so in the PR; the baseline moves
   only by re-deriving it from a new committed results folder.
5. Tag `vX.Y.Z`, then push main and the tag together:
   `git push --atomic origin main vX.Y.Z`. The installer on main fetches that
   tag, so neither may land without the other. The tag starts
   `.github/workflows/flow-release.yml`: it checks the versions against the tag,
   tests bendit-flow, builds `bendit-flow-{darwin,linux}-{arm64,x64}` and
   `checksums.txt`, and attaches them to a **draft** GitHub release. CI never
   publishes the release, npm or Homebrew.
6. Publish, **only after the repo is public**, by the owner, from their own
   accounts:
   - The GitHub release: download your machine's binary and `checksums.txt`
     from the draft, `shasum -a 256 -c --ignore-missing checksums.txt`, run the
     binary with `--version`, then publish the draft. Publishing runs the
     release workflow's install smoke on Linux and both macOS CPUs, and
     `.github/workflows/install-smoke.yml`, which installs bendit from the tag
     with the curl installer on clean macOS and Linux runners and requires its
     doctor to say READY or DEGRADED.
   - npm, bendit: `npm publish` in `packages/npm`.
   - npm, bendit-flow: download the `npm-packages` artifact of the release
     run (one `.tgz` per package, laid out from `packages/flow-npm`), then
     publish the four platform packages first and the launcher last, so it
     never lands with a dependency npm cannot find:
     `for p in darwin-arm64 darwin-x64 linux-x64 linux-arm64; do npm publish bendit-flow-$p-X.Y.Z.tgz --access public; done && npm publish bendit-flow-X.Y.Z.tgz --access public`
     (an `-rc.N` version adds `--tag next` to each).
   - PyPI, in `packages/pypi`:
     `python3 -m pip install build twine`, then `rm -rf dist`,
     `python3 -m build`, check the wheel holds the installer
     (`unzip -l dist/*.whl | grep bendit/install.sh`), and `twine upload dist/*`.
   - Then run the **install smoke (bendit)** workflow by hand
     (workflow_dispatch) with the tag. With `packages` on, it also installs
     through the npm and PyPI packages just published, and runs the doctor
     after each install. It needs no secret and publishes nothing. To try its
     steps offline first, run `bash plugins/bendit/scripts/install-smoke.test.sh`.
7. Homebrew, after the release is published (the formulas need the tag
   tarball and the release's binaries). Push both to `VedangP57/homebrew-tap`.
   bendit: the template is `packages/homebrew/bendit.rb.tmpl`; it takes the
   version and the tarball's sha256, never a copy of `install.sh`:
   `curl -fsSL https://github.com/VedangP57/bendit/archive/refs/tags/vX.Y.Z.tar.gz | shasum -a 256`,
   then `bash packages/homebrew/render.sh X.Y.Z <sha256> > bendit.rb`, push it
   as `Formula/bendit.rb`, and verify with
   `brew install vedangp57/tap/bendit && bendit --version`.
   bendit-flow: `curl -fsSLO https://github.com/VedangP57/bendit/releases/download/vX.Y.Z/checksums.txt`,
   then `bash packages/homebrew/render-flow.sh X.Y.Z checksums.txt > bendit-flow.rb`,
   push it as `Formula/bendit-flow.rb`, and verify with
   `brew install vedangp57/tap/bendit-flow && bendit-flow --version`.

## Reporting bugs and ideas

Use the issue templates. For anything security-related, see
[SECURITY.md](SECURITY.md) and do not open a public issue.
