# Bounded build and artifact storage

The managed build for a checkout that has the project’s local signing identity is:

```sh
python3 scripts/bounded_build.py run
```

Run from the repository root. This is build-only: no install, launch, publication,
credential change, shared-service change or cleanup scheduler. The existing raw
build scripts remain low-level escape hatches, not session-default entry points.
They have the same 30 GiB warning and 20 GiB hard start floor. For a build without the local signing certificate, use the [ad-hoc Xcode command](../README.md#build-from-source-on-macos).

## Identity and ownership

`scripts/bounded-build.json` names the command, output, temporary packaging copies,
verification commands, explicit dependencies, toolchain and operation headroom.
The fingerprint includes Git HEAD, tracked **and nonignored untracked** source
bytes/modes/deletions, configuration/arguments, platform, toolchain command output,
and the effective allowlisted environment. Explicit external inputs are hashed;
model files and their parent stores are never cleanup targets. Environment values
are hashed in identity, not dumped in receipts. Inherited GitHub tokens are not
forwarded. An unset required dependency override fails before building.

Services Hub's canonical managed target preserves the existing local signing and
Xcode configuration. It retains one incremental `.xcbuild` cache and emits the
app under `.bounded-output`. It never starts Services Hub, changes signing identity,
or touches service manifests or jobs. Developer ID distribution is a separate [staging workflow](DISTRIBUTION.md).

Each repository/configuration has one shared registry in `.tic-tools-builds/`
beside the canonical repository, keyed by Git common-directory identity plus
configuration name. This location does not depend on profile-rewritten `HOME`. Worktrees therefore contend for the same lock,
not separate candidate histories. `--store` is an explicit testing/custom-location
override, not a reason to create a new registry each session. No artifact is adopted
from legacy paths automatically: a pre-existing unowned output causes refusal.
The source worktree and its incremental compiler cache remain in place; no whole
source, venv or app copy is made just for review evidence.

A successful build records one **candidate** only after the verification commands
and the input-stability check pass. Matching inputs rehash/reverify that artifact
and return `REUSED` without executing the builder. A failure is never cached as a
verified artifact. A changed candidate blocks rebuilding until its owner explicitly
accepts or rejects it. Existing installed/accepted artifacts outside this registry
are never moved, replaced, retired or inferred from version/mtime.

## Owner-reviewed transitions

```sh
python3 scripts/bounded_build.py status
python3 scripts/bounded_build.py identity
# Only after owner acceptance of the exact candidate:
python3 scripts/bounded_build.py accept --fingerprint EXACT_FINGERPRINT
# Or explicit rejection, which changes eligibility but deletes nothing:
python3 scripts/bounded_build.py reject --fingerprint EXACT_FINGERPRINT
# Inspect the exact generated set; show it to the owner:
python3 scripts/bounded_build.py plan
# Only after approval of that exact plan:
python3 scripts/bounded_build.py clean --approval EXACT_APPROVAL_SHA256
```

Acceptance means **local artifact acceptance**, never deployment. It moves bytes
into the registry's current slot, preserving the versioned filename. A prior
current becomes superseded; no third build may begin until its reviewed closeout.
Default retention is one current plus one temporary candidate. A rejected/failed
candidate also requires closeout before the next build. Declared packaging scratch
is eligible after verification, not indefinitely kept per session. The plan is a
state/content-bound approval manifest; current and candidate never appear in it.
Required source/license material and useful bounded compiler caches stay separate.

Cleanup is limited to registered generated paths. It checks unchanged hashes,
tracked-source exclusion, active process references, open files via `lsof`, and
no symlinks/hardlinks/special files. Unknown paths, moved data, foreign worktrees,
active locks and interrupted ownership fail closed. All workers must use the
manager; it is not a filesystem sandbox against an arbitrary external process
racing a raw build. An interrupted `pending` state requires explicit inspection,
not guessed stale-PID deletion. A symlink-bearing artifact likewise needs an
explicit owner-reviewed alternative; this conservative manager never traverses
or unlinks symlinks. Do not change the safety rules just to make cleanup pass.

## Headroom and closeout

Warn below 30 GiB; refuse bulk work below 20 GiB. The managed command additionally
reserves the configured operation estimate above that floor. No environment override silently bypasses the hard floor.

Keep a compact receipt: source SHA, input fingerprint, result, artifact hash, focused
logs/tests and necessary screenshots; no session-named build directories. Retain
at most one bounded compiler cache for each actual configuration/active lane.
Exceptions need an owner, a reason and an event/expiry for reconsideration.
Legacy artifacts and dirty/unmerged worktrees require a separate reconciled,
owner-approved manifest; this manager deliberately refuses to import or delete them.

## Focused verification

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -p test_bounded_build.py -v
```

The suite uses real sandbox Git repositories and actual tiny builder/verifier
subprocesses. It exercises unchanged-input reuse, changed-input rebuild, protection,
locking, rejection/promotion, exact cleanup approval, open-file refusal and headroom.
Those tests do not claim a new product build or a new installed-app runtime pass.
