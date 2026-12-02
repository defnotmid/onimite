# overdrive

fframes' `overdrive` example, "OVERDRIVE", written the onimite way: a 13 second trailer. A red
sports car races down a wet neon road at night and jumps. In the air it flips forward and
turns into a robot, its 22 body panels flying onto the skeleton. It lands on the drop in a
shock wave and powers up under callouts. Then it opens a cannon in its forearm, charges it
and fires. Finally it leaps back into car form, passes the camera and drives off into the fog
under the title. 1920x1080, 60 fps.

```sh
examples/fframes/fetch.sh     # the fonts
onimite render examples/fframes/overdrive/video.lua -o overdrive.mp4
```

The sound is composed in `track.lua`. The score is a `song{}` at 120 bpm in D minor. It has
the skill library's 909 kit, a saw bass whose filter opens through the drive, off-beat
supersaw stabs, a pad, risers and booms. Its sections (drive, flight, stand, fight, tail)
and markers are the film's clock: `story.lua` reads every moment of the story from them with
`score.time`. Each effect is a `sound{}` clip built from rows of nodes of its own: the
engine and its gear change, the servos, the four panel clanks, the cannon opening, the
charge, the blast, the launch, the landing, the pass-by and the title's gong. As in the
original, the clips are placed from the event list that moves the picture, so each panel
that locks in is a clank.

- **The robot** (`robot.lua`) is a skeleton of bones posed by `mat4_*` forward kinematics.
  Its quaternion poses (packed, tuck, landing, stand, aim, crouch) are blended with
  `quat_slerp`. The parts are built-in geometries: rounded boxes, cylinders, tori, lathes,
  and extruded outlines for the crest, fins, feet, doors, fenders and tires. As in the
  original, each of the 22 panels has a place on the car and on a bone, a delay, an arc and
  a spin.
- **The story** (`story.lua`) covers the drive, the ballistic flip, the landing, the poses,
  the nine shots and the event list. Each shot is a camera that rolls through its `up` and
  shakes with `noise`. The story's moments are the song's markers.
- **The road** (`stage.lua`) is wet asphalt. It reflects a night studio, which `night.sksl`
  draws and `bake{}` turns into the view's `environment`. The lane dashes, the neon pylons
  and their streaks on the road, and the towers of the skyline are instanced meshes. The
  towers' windows are a baked emissive map. A moon light casts the shadows, and two rim
  lights come on while the robot stands.
- **The effects** (`fx.lua`):
  - The headlights are a spot light and two additive cones with a baked falloff.
  - The landing has a shock ring, a flash and instanced debris.
  - The cannon has its charge (line segments spiralling into the muzzle), a flash and a
    beam.
  - The spark bursts are particle emitters, made once: at each panel's lock, at the
    landing and at the shot.
  - The rain is one line-segments mesh that moves with the camera.
- **The HUD** (`hud.lua`) is 2D over the view: readouts, callouts pinned to the robot's
  parts with `view3d_project`, brackets around its head, ENGAGE, the title with its cyan and
  magenta copies, the letterbox, the flashes and the fade.
- **The fast shots** blur through `motion_blur`: the drive, the flip and the landing, then
  the leap and the car leaving. They use the original's half-open shutter.

What differs from fframes:

- The score and the effects come from `song{}` and `sound{}` rather than the original's
  synthesized WAV files.
- Some moments are moved onto the score's grid:
  - The last panel of the transformation locks on a beat, so the change ends at 3.5 s
    (3.6 s in the original).
  - The change back into a car ends at 10.25 s (10.35 s).
  - The callouts and the pass-by fall on eighth notes.
  - The engine changes gear at 1 s.
  - The servos start at the launch and at the leap.
- The other panel clanks follow the picture rather than the beat. `inspect` reports them as
  off the beat, and they stay there on purpose.
- The sparks are dots rather than streaks.
- The debris is low-poly flat-shaded spheres.
- The shadows use onimite's PCF filtering, without the original's softness and strength.
- The camera's roll and shake are written with `up` and `noise`.

Fonts: Anton and IBM Plex Mono, SIL Open Font License.
