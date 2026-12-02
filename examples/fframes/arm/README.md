# arm

fframes' `arm` example, "FFRAMES, ASSEMBLED", written the onimite way. It is a 36 second film
about a lab robot with a camera eye:

1. The lab lights flicker on and the robot wakes up.
2. It sees the camera, then spells `fframes` with letter pieces from a rack.
3. It gets faster and too confident, and in a spin it throws the "a" across the floor. The
   music stops like a tape, and crickets fill the silence.
4. It looks at the letter, then into the camera, and sighs.
5. It picks the letter up carefully, puts it in its place, pats it, completes the word and
   bows.

1920x1080, 60 fps.

```sh
examples/fframes/fetch.sh     # needs fframes' arm-soundtrack (cargo build --release -p arm-example)
onimite render examples/fframes/arm/video.lua -o arm.mp4
```

The score and every sound effect are the original's. `fetch.sh` runs its `arm-soundtrack`
and copies the WAVs into `media/`. The film places them at the story's events.

- **The robot** (`arm.lua`) is a tree of groups, one for each joint. Each joint's frame holds
  built-in geometries: rounded boxes, a lathe, extruded plates and lettering, and instanced
  bolts and fins. Its inverse kinematics are analytic, on `mat4_*` transforms.
- **The lab** (`lab.lua`):
  - The concrete's colour and roughness maps and the floor paint are `bake{}` images, drawn
    when the script loads.
  - The studio light is the original's, baked by `studio.sksl` and used as the view's
    `environment`.
  - The floor mirrors the scene through the view's `reflector`.
- **The performance** (`story.lua`) is a list of keys with the original's easings.
  - The throw is `physics3d{}`, and its contacts place the clatters.
  - From the "a"'s return on, a second `physics3d{}` holds the arm's forearm, wrist, hand
    and fingers as kinematic bodies on the keys. Each placed letter is a body resting in its
    slot, so what the arm touches moves as it would.
- **The lens:** each shot's camera has a `focus` and an `f_stop`, so it keeps sharp what the
  original focuses on.

What differs from fframes:

- The throw is Box3D's, so the letter lands on its face and the robot picks it up from
  behind.
- The arm touches the letters physically. The swing after the "a" is placed knocks it over,
  and it stays on the floor; the original's arm passes through it.
- The letters' slots follow Inter's kerning.

Fonts: Inter and IBM Plex Mono, SIL Open Font License.
