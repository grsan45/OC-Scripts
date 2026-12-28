---
name: render-scene
description: Create or update the GuideME-style GameScene pictures of in-game block setups used in script READMEs. Use when a script needs external components (adapters, transposers, AE2, GregTech machines), when a setup changes, or when a block has to be added to the block catalog.
---

# Rendering in-game setups

A scene is an `.mdx` file holding one `<GameScene>` in
[GuideME syntax](https://guideme.appliedenergistics.org). GitHub cannot show that
tag, so `scripts/render_scene.py` turns it into a PNG, and both are committed:

    <script>/scenes/<name>.mdx
    <script>/scenes/<name>.png

The renderer is generic. What differs per mod (which texture goes on which face,
tints, shapes) lives in `blocks.json`. Adding a block means adding an entry there,
not changing the Python code.

## Requirements

- Python with `pillow` and `numpy`. Use a virtual environment outside the repo.
- `MC_INSTANCE` set to the client's `.minecraft` folder (the one with `mods/` and
  `resourcepacks/`), or pass `--instance`. If you do not know it, ask the user.

Textures are looked up in the resource packs enabled in the client's `options.txt`,
then in the mod jars in `mods/`. The jars are the installed versions, so prefer them
over a mod's GitHub repo. `--pack` overrides which packs are used. The user plays
with Modernity (https://github.com/ModernityGTNH/Modernity-GTNH, branch `29x` for
GTNH 2.9). It has no OpenComputers block textures, so those always come from the jar.

## Steps

1. Write the scene. Copy an existing one, such as
   `fluidexport/scenes/basic.mdx`.
2. Add blocks missing from `blocks.json` (see below).
3. Render: `python .claude/skills/render-scene/scripts/render_scene.py render <script>/scenes/<name>.mdx`
4. **Open the PNG and look at it.** Check that every important block is visible,
   that faces point the right way, that labels are readable, and that no line covers
   a block other than its own.
5. Read the texture list the command prints. Each line says which pack or jar the
   texture came from. A block that should be in the pack but came from a jar usually
   means the pack uses another file name.
6. Check the setup against what the script needs. The picture is what people copy.

## Style

- **Label only what the reader could get wrong or not recognize**: adapters,
  transposers, interfaces, buses, machines, and details such as which way an output
  face points.
- **Word orientation notes by what the block does**, such as "Super Tank, output facing
  away from the bus", not "output face not at the bus".
- **Never label the obvious**: the computer case, the screen, the keyboard, or an ME
  cable that just leads to the network.
- **Lines must not cover other components.** A line may cross the block it belongs
  to, then has to run through empty space to its label. The renderer routes lines this
  way and stops with an error if it cannot. Then turn the camera, move blocks apart or
  drop the label. Do not loosen the check.
- **Use tier 3 OpenComputers blocks** (`OpenComputers:case3`,
  `OpenComputers:screen3`). The user prefers how they look. If a lower tier is enough,
  say so in the README.

## Scene syntax

Supported tags: `Block`, `BlockAnnotation` and `IsometricCamera`. Coordinates are
integers: +x east, +y up, +z south. The default camera (yaw 225, pitch 30) shows the
north, east and top faces, and +x runs toward the lower left.

| Attribute | On | Meaning |
|---|---|---|
| `p:facing` | Block | Direction the block's front points |
| `connect` | Block | Extra directions a cable reaches out to, such as `"north up"` |
| `color` | BlockAnnotation | Label color |
| `side` | BlockAnnotation | Force the label to the `left` or `right`. Normally not needed |

`connect` and `side` are additions of this renderer. Block ids are keys in
`blocks.json`. They follow registry names where possible, but GregTech machines all
share one block id, so those keys are made up. A scene therefore may need small
changes before GuideNH can show it in game.

Cables connect by themselves to neighbors in the same `network` (`oc` or `me`). If a
cable does not connect in the picture, it probably would not in game either. Parts,
such as an export bus, go in the same position as the cable they sit on.

## Adding a block to blocks.json

1. **Find how the mod draws it.** Read the source at the tag matching the installed
   version: `registerBlockIcons` and `getIcon` for the textures of each face, and the
   block's renderer for the shape. GregTech machines use `getTexture`. Do not guess
   from file names.
2. **Find the textures:** `render_scene.py find 'opencomputers:blocks/adapter'` takes
   a regex and lists matches with the packs and jars that contain them.
3. **Look at them:** `render_scene.py show <texture>... -o sheet.png`. Save the sheet
   outside the repo.
4. **Write the entry**, with a `source` naming the class you read.

Entry fields:

| Field | Meaning |
|---|---|
| `source` | Where shape and textures come from |
| `boxes` | List of `from`, `to` (0 to 16) and `faces` |
| `front` | Direction the front points in `boxes`, default `north` |
| `network` | Networks the block joins, for cables |
| `arm`, `plug` | Cables only: the box reaching a neighbor, and the thicker end drawn against non-cables. Both are written for the north direction |

`faces` keys are looked up in this order: the direction (`up`, `north`, ...), then
`side` or `ends` (top and bottom), then `all`. A face without a match is not drawn.
A value is a texture, or a list of layers with the bottom one first. A layer is a
name or `{"texture": ..., "tint": "#rrggbb", "optional": true}`.

## Pitfalls

- Never point a scene at a texture that only looks similar. A missing texture stops
  the render on purpose.
- Many textures are grayscale and tinted in code (OpenComputers tiers, GregTech
  casings). Without `tint` the block has the wrong color. GregTech's default casing
  tint comes from the client config and is white (none) on the user's client.
- Animated textures are vertical strips. The first frame is used.
- Connected textures (MyCTMLib) and in-world effects are not rendered.
- Do not commit extracted texture files. Rendered pictures are fine.
