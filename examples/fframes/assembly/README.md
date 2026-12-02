# assembly

fframes' `assembly` example, "UNIT 01", written the onimite way: an 11 second film in a white
void, where a slender robot assembles itself from 13 parts. Each part glides in tumbling from
outside the frame, hovers for a moment and snaps into place on a beat of a 100 bpm drone,
from the seventh part on every half beat. The camera makes one slow orbit. At the end the
orange line across the visor lights up, the head turns to the lens and the title comes in.
1920x1080, 60 fps.

```sh
examples/fframes/fetch.sh     # the fonts
onimite render examples/fframes/assembly/video.lua -o assembly.mp4
```

The sound is composed in `track.lua`, after the original's soundtrack. The drone is a
`song{}` in A dorian at 100 bpm: A1 and its fifth, detuned left and right, over low-passed
air. The song is also the clock, since video.lua reads each snap's beat with `score.time`.
Each part's air, its snap (a click, a struck wooden body and a falling sub) and the visor's
chime are `sound{}` clips, each made from its own row of nodes. They are placed on the same
beats the picture uses.

- **The parts** are built once, as tables of meshes: rounded boxes, a lathe for the torso,
  an extruded profile for each foot, and one unit sphere scaled for every joint. Each part
  is a group moving in its own frame. It glides along a slow path, stops short, hovers and
  snaps, turning out of a tumble about an axis of its own. Each snap pushes the body down a
  little.
- **The studio** is the original's light, baked by `studio.sksl` through `bake{}` and used
  as the view's `environment`. The view's background is transparent, so a radial gradient
  under it makes the white void. The floor is a `ShadowMaterial` that shows only the
  robot's shadow.
- **The camera** orbits once and pushes in from the head's turn. Each snap shakes it: smooth
  `noise` moves its target, and it rolls through its `up`.
- **The overlay** is 2D text over the view: the count, the name of the last part, the title
  and the fades.

What differs from fframes:

- The score and the effects come from `song{}` and `sound{}` rather than the original's
  synthesized WAV files. The tempo, the events and the instruments follow the original.
- The shadow uses onimite's PCF filtering. The original sets its sun's shadow softness.
- The shake is written with `noise`. fframes has a built-in camera shake.

Fonts: IBM Plex Mono, SIL Open Font License.
