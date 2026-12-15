# How the two branches fit together

**`main`** is the pack and nothing else: `reshade-shaders/`, `README.md`, `CHANGELOG.md`, `CREDITS.md`, `LICENSE`
and `.gitignore`. That is what a user downloads and copies into their game. Research, references, audits, review/task
documents, `.afk/` notes, scratch files, cloned reference repositories, internal tooling and personal material
never belong on `main`; if it is not part of the installed pack, it is not a `main` file.

**`dev`** is the working branch and everything else at the owner's discretion: the pack plus the material that
builds, verifies and extends it (including the add-on source), research/reference material, internal notes and WIP.
The owner decides what is allowed
there and what is okay to share. The material that builds and verifies the pack is:

| here | what it is |
|---|---|
| `camera-db.json` | the source of truth for all fourteen bodies, rendered into `HC_SensorProfiles.fxh` |
| `tools/gen_camera_profiles.py` | that renderer. It holds no numbers of its own and fails when the header disagrees |
| `tools/tests/run_tests.py` | the verification harness: ~4200 checks over the shaders, the tables and the physics |
| `tools/matrix_check.py` | compares our derived colour matrices against Adobe's measured ones |
| `tools/gen_sensor_fpn.py`, `gen_bluenoise.py`, `aperture2dds.py`, ... | the generators for the baked textures |
| `tools/check_assets.py`, `cfa/olpf/dof/dirt/..._check.py` | the individual checks the harness calls |
| `CAMERA-DB.md` | what is measured, what is derived and what is a class prior |

Research notes, review/task documents, reference repositories, scratch files and personal material are
**never on `main`**. They may live on `dev` at the owner's discretion; whether a particular piece is shared
publicly is the owner's decision, not a side effect of keeping it in the working tree.

## No `afk/*` branches

Do not create `afk/<date>` or other per-run branches. AFK/unattended work runs on `dev`; when the current
working tree is dirty, use a separate `git worktree` on `dev` and leave the original tree exactly as it was.
Existing `afk/*` branches are historical evidence only; do not build new work on them. Commit locally on
`dev`, and let the owner decide what a release takes to `main`.

## Two things the harness needs that are not in this repository

- `tools/fxcheck/` - the ReShade shader compiler. In this checkout it is a symlink into the maintainer's installed
  skills, so it is not published. `run_tests.py` stops with a clear message when it is missing, and the push gate skips
  the compile step rather than failing.
- `tools/apod_check.py` reads reference bokeh kernels from a local folder, overridable with `HC_REF_APERTURE`.

## Releasing

Shader work happens on `dev`. Main receives the pack paths only:

```bash
git checkout main
git checkout dev -- reshade-shaders README.md CHANGELOG.md CREDITS.md
git status                     # the tooling must not appear here
```

The generated `HC_SensorProfiles.fxh` header names the `_dev/...` paths it came from and says they are on the dev
branch, so it is honest on either branch.

Both branches are pushed separately, and the push gate binds its acknowledgement to the commit being pushed - so it
runs once per branch, with that branch checked out:

```bash
_dev/tools/push_gate.sh ack && git push -u origin dev
# then, for a release
git checkout main && _dev/tools/push_gate.sh ack && git push origin main   # the gate is not in main's tree
```

## Working here

Stay on `dev` (never create an `afk/*` branch). The harness reads `_dev/camera-db.json` and writes `reshade-shaders/.../HC_SensorProfiles.fxh`, and
`git checkout main` removes the tracked `_dev/` files from the working tree - they come back with `git checkout dev`,
but the message is worth knowing before it surprises you.

## Adding a feature from a mixed working tree

When several features and WIP edits are sitting together in one checkout, do not switch branches in that checkout and
do not copy whole files. Give each destination branch its own `git worktree` so the mixed tree stays untouched; then
copy only the feature's files and hunks into each worktree, run that branch's gates, and commit there. The scopes and
motion split (2026-12-15) is the worked example.

1. **List what the feature owns.** New `.fx`/`.fxh` files, shared-state declarations used by it, UI/ordering changes,
   README/CHANGELOG/CREDITS rows, harness blocks, add-on order entries. For scopes that was `HC_Scopes.fx`,
   `HC_SceneTap` in `HC_Camera.fxh`, the `AeSceneTap` pass in `HC_AutoExposure.fx`, the sensor's Debug View
   cleanup in `HC_DigitalSensor.fx`, and the `HC_CameraLink.fx` ordering row. For motion/shutter it was the
   `HC_Motion*` files, `HC_Shutter.fx`, their tests, and the motion rows in the ordering/README/add-on.
2. **Split shared files by hunk, not by file.** `HC_Camera.fxh`, `HC_AutoExposure.fx`, `HC_CameraLink.fx` and
   `HC_DigitalSensor.fx` carry unrelated WIP in the mixed tree. Port only the feature's block; the rest stays behind.
3. **`main` receives the pack paths only:** the feature's shaders and their shared dependencies,
   `README.md`, `CHANGELOG.md`, `CREDITS.md`, and the branch's own ordering list. No `_dev/`, tests, add-on or
   research material. The ordering list and README must include every effect that branch ships and nothing it does
   not: `main` appends `HC Scopes` as stage 13; `dev` has Motion 10, Shutter 11, Auto Exposure 12, Digital Sensor 13,
   Mastering 14, Scopes 15.
4. **`dev` receives the pack changes plus `_dev/tools/tests/run_tests.py`, the add-on order entry and the branch
   docs.** Port the feature's `test_<name>` block and only the cross-file checks it needs: shared-texture ownership,
   entry-point tiers, the ordering stage count, README rows, the sensor Debug View, and the add-on order. Do not
   port tests for WIP that is staying behind; they will fail against this branch's older shaders.
5. **Run the gates on each worktree.** At minimum `rescheck` every `.fx` on both branches; on `dev` run
   `python3 _dev/tools/tests/run_tests.py` and `check_assets.py`. `_dev/tools/fxcheck` is local and not tracked, so
   link it into a fresh dev worktree before running the harness.
6. **Commit locally on the target branch; push only when asked.** The push gate is per branch, as above. Research
   branches start from the finished `dev`, use `research/<name>` (never `afk/*`), and carry their plan and notes in
   `_dev/research/<name>/`; they are never merged wholesale into `main`.
