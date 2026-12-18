# camera-db

The database behind `reshade-shaders/Shaders/HCamphicsPhotoTools/HC_SensorProfiles.fxh`, and the script that renders it.

Fourteen camera bodies, one JSON entry each: colour primaries, the delivered photosite count, gate dimensions and pixel
pitch, CFA type, read noise and full well, fixed-pattern figures, the delivered format, and the dark/thermal figures.
The shader header is generated from this file and must not be edited by hand - if a number in the pack is wrong, it is
wrong here.

```bash
python3 camera-db/gen_camera_profiles.py           # rewrite the shader header
python3 camera-db/gen_camera_profiles.py --check    # fail if the header disagrees with this file
```

The script holds no numbers of its own. It derives the matrices from the published primaries, formats the tables, and
fails on drift - so there is exactly one place to change a figure, which is the point of having this at all.

## What is measured and what is not

Provenance is recorded **per field**, not per group, because a body's gate is a manufacturer specification and its tone
curve is a class prior - one status for the pair would hide the only thing worth knowing. The `parameters` block holds a
status and a note for every field prefix; a body's own `provenance` block holds the exceptions, which are exactly the
fields somebody bothered to find out.

| status | meaning |
|---|---|
| `sourced` | a manufacturer or standards document states it |
| `derived` | computed from something sourced - the matrices from primaries, the photosite count from a raster, chroma subsampling from the delivered bit depth |
| `presence` | whether a feature exists is published; the value is not (the anti-aliasing filter) |
| `class` | a prior for that class of sensor |
| `estimate` | nobody publishes it at all, and the note says what it rests on |
| `unmodelled` | the field exists but no claim is made |

Three rules are enforced rather than described, because each of them was a real error once:

- a CCD body cannot carry column or row fixed pattern - one output amplifier means no column electronics to leave an
  offset - so its `fpn` must be `derived` and the value 0;
- a sensor with no colour filter array has nothing for colour noise to correlate over, so its `cfa.quantum` must be
  `derived`;
- a subsampled delivery follows its bit depth, so `deliver.chromaSub` cannot be a prior on a body whose depth is known.

```bash
python3 _dev/tools/camera_db.py --check-provenance   # every field classified, and none guessed that is decided
python3 _dev/tools/camera_db.py gaps                 # the same thing, per field, with the exceptions and their reasons
```

The honest summary of the current state:

- **Measured or published:** gate dimensions and pixel pitch, delivered bit depth, anti-aliasing filter presence,
  readout architecture, the photosite counts that appear in a manufacturer raster, and delivered chroma subsampling
  for the five bodies that use it (VX1000's 4:1:1 is sourced; the other four are derived from their bit depth).
- **Derived:** every colour matrix, from the manufacturer's published primaries, cross-checked against Adobe's measured
  `ColorMatrix` where one exists (`sources.primaries`), plus `clipKnee` from headroom and the derived chroma subsampling.
- **Class priors:** tone curves, CFA chroma and edge-enhancement scales, crosstalk, fixed-pattern magnitudes, and most
  of the five dark/thermal figures (`clipKnee` is derived and Hasselblad's PRNU is sourced). Read noise and full well
  are class-typical per body rather than measured; their *shape* against ISO is fitted from published camera noise
  profiles, their per-body magnitude is not.

Two fields exist specifically so the shader can refuse an impossible combination: `readout` (`CCD` or `CMOS`, which
decides whether column fixed pattern can exist at all) and `gate.mp` (the delivered photosites, which is not always the
gate divided by the pitch - the D16 reads a window of its die, and a phone bins its output).

## What is not published here

The full verification harness, the research notes and the reference corpus are development material and stay out of
this repository. That harness is what produced the provenance above: it cross-checks the generated tables, the
arithmetic in the shaders, and a set of physical invariants (a CCD cannot carry column fixed pattern, a sensor with no
colour filter array cannot have a demosaic quantum, only a CCD can smear, and so on). If you are changing figures here
and want to do it the way this file was built, the rule is simple: every number either cites something or says in its
note that it is a prior, and anything derivable gets a check.

## Lens surface and protector controls

The shared front-surface condition (`Groove Depth`, `Groove Angle`, `Wipe Cross`, `Micro Roughness`,
`Groove Count`, `Groove Width`, `Groove Length`, `Groove Spread`, `Groove Seed`, `Oil Thickness`,
`Oil Fill`) and protector-glass controls (`Protector`, `Glass Index`, `Protector Tilt`,
`Protector Angle`, `Glass Thickness`, `Protector Tint`) are live `HC_CameraLink.fx` sliders. They are
published as-is and are **not** per-lens database rows: lens presets used to carry F/G/H/I/J tables
that zeroed these controls whenever a preset was active, and those tables were removed. Dust
(`LensDirt*`) has always worked this way. `camera_db.py --check-lenses` checks the remaining optical
lens tables A-E and the bundle mapping; the provenance and research notes are in
`_dev/research/defaults-protector.md`. The multi-groove shape defaults (count 4, width/length/spread 1,
seed 7) are artistic priors and are inert while `grooveDepth` is 0.

## Credits

The primaries and format figures come from manufacturer colour-science documentation, camera specifications and
published lens/sensor measurements; see `CREDITS.md` in the repository root. The matrix derivation follows the standard
published-primaries construction, and the sensor figures follow the ISET end-to-end model (Farrell, Catrysse and
Wandell, 2012) whose structure the shader implements.
