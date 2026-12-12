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

Every parameter carries a `status` and a note in the `parameters` block, and the notes are not decoration:

| status | meaning |
|---|---|
| `sourced` | a manufacturer or standards document states it |
| `derived` | computed from something sourced (the colour matrices, from primaries) |
| `sourced-presence` | whether a feature exists is published; the value is not (the anti-aliasing filter flag) |
| `mixed` | some bodies sourced, some class priors, and each entry says which |
| `class` / `estimate` | nobody publishes it, and the note says what prior it came from |

The honest summary of the current state:

- **Measured or published:** gate dimensions and pixel pitch, delivered bit depth, anti-aliasing filter presence,
  delivered chroma subsampling for the two bodies that use it, readout architecture, and the photosite counts that
  appear in a manufacturer raster.
- **Derived:** every colour matrix, from the manufacturer's published primaries, cross-checked against Adobe's measured
  `ColorMatrix` where one exists (`sources.primaries`).
- **Class priors:** tone curves, CFA chroma and edge-enhancement scales, crosstalk, fixed-pattern magnitudes, and the
  four dark/thermal figures. Read noise and full well are class-typical per body rather than measured; their *shape*
  against ISO is fitted from published camera noise profiles, their per-body magnitude is not.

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

## Credits

The primaries and format figures come from manufacturer colour-science documentation, camera specifications and
published lens/sensor measurements; see `CREDITS.md` in the repository root. The matrix derivation follows the standard
published-primaries construction, and the sensor figures follow the ISET end-to-end model (Farrell, Catrysse and
Wandell, 2012) whose structure the shader implements.
