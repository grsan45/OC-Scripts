# OpenComputers scripts for GT New Horizons

Lua scripts for OpenComputers computers (OpenOS) in the user's GTNH playthrough. They
run in game, not on this machine.

## Structure

    CLAUDE.md   LICENSE (GPLv3)   README.md      nothing else in the root
    <script>/
      <script>.lua       one self-contained file, no shared modules
      README.md          what it does, setup, usage, troubleshooting
      scenes/*.mdx       GuideME-style scene of a possible setup
      scenes/*.png       its render, shown in the script's README
    .claude/skills/render-scene/     makes the renders

## Adding or changing a script

- New script: new folder as above, and a row in the script table of `README.md`.
- Every script README gives the `wget` command as the primary way to install it, marked
  "(Internet Card required)":
  `wget https://raw.githubusercontent.com/grsan45/OC-Scripts/main/<script>/<script>.lua /home/<script>.lua`.
  Renaming or moving a script breaks that URL, so update the READMEs with it.
- Changed behavior, setup, keys or messages: update the script's README in the same
  change. Update the root `README.md` if its description no longer fits.
- Scripts that need external components (adapter, transposer, machines, ...) need at
  least one scene. Use the `render-scene` skill. Re-render when the setup changes.
- Use American spelling everywhere (liter, canceled, gray, center): docs, comments, code
  and on-screen text. Names from an API, a mod or a texture stay as they are.
- Call the setup section "Example Setup". A scene shows one possible layout, so put the
  actual restrictions in a GitHub note block (`> [!NOTE]`) below it.
- Update this file when you learn something the next agent would otherwise have to
  rediscover.

## Versions

The user's server and client run GTNH **2.9.0**:

| Mod | Version (git tag) |
|---|---|
| OpenComputers | 1.12.68-GTNH |
| Applied-Energistics-2-Unofficial | rv3-beta-1095-GTNH |
| AE2FluidCraft-Rework | 1.5.116-gtnh |
| GT5-Unofficial | 5.09.54.265 |

Versions for other releases are in `releases/manifests/` of
`GTNewHorizons/DreamAssemblerXXL`. Check the jar names in `mods/` if in doubt.

GTNH's forks differ a lot from upstream, so upstream wikis and older scripts are often
wrong. **Read the source at the matching tag** on `github.com/GTNewHorizons`. In
OpenComputers, `@Callback` methods under
`src/main/scala/li/cil/oc/integration/<mod>/` and `server/component/` are the API.

## Pitfalls

Lua and OpenOS:

- Computers can run Lua 5.2, 5.3 or 5.4. Write code that works in all of them, and
  pass whole numbers with `math.floor` where the API wants integers.
- Direct API calls can throw. Wrap `component.invoke` in `pcall`. Failures can also
  come back as `nil, reason`.
- Most component calls take a game tick. Avoid needless calls in loops.
- Ctrl+C arrives as an `interrupted` event. Clean up before leaving, and assume the
  computer can lose power at any point: save what must be undone to a file.
- Escape closes the screen GUI, so it cannot be used as a key.
- Screens can be 50x16 in black and white (tier 1). Do not rely on color alone.

Transposers and tanks:

- `transferFluid` counts source tanks from **0**, all other calls from 1. It throws if
  that source tank is empty.
- After a transfer the whole computer pauses for amount / rate. Move about one
  second's worth at a time. The transposer available in 2.9 does 2,560 L/s, not the
  16,000 in the default config, so use `getFluidTransferRate()`. More transposers on
  the same computer do not help.
- A GregTech tank set to void reports a capacity of 2147483647 and claims to accept
  everything. It does not accept fluid through its output (front) face by default. A
  locked tank can report a fluid name with an amount of 0.

AE2:

- The ME Dual Interface block is one component, `fluid_interface`, that can also read
  the network. No adapter on the controller is needed. The panel version has an extra
  `side` argument on its methods.
- `setFluidInterfaceConfiguration(slot, {name = ...})` takes a table, not a database
  entry. Each of the 6 slots holds 16,000 L. Leaving out the table clears the slot.
- `fluid_exportbus` works per cable block, with `side` as the first argument. It keeps
  running when the computer is off. Its speed ramps up over many seconds, and its GUI
  can show a slot as filled after it was cleared.

## Testing

There is no automated test setup. For anything that moves items or fluids, simulate
the components in a mock based on the mod source and run the script against it on Lua
5.2, 5.3 and 5.4 (the Python package `lupa` bundles all three). Then give the user
short, concrete steps to try in game. Say clearly what was only simulated.

## Getting a script into the game

- Players download it with `wget`, which gets what is pushed to `main`. GitHub can serve
  the old file for a few minutes after a push.
- For testing unpushed changes, copy the file to `<world>/opencomputers/<hard disk uuid>/home/`. With
  `bufferChanges=false` in `config/OpenComputers.cfg`, a running server sees it at
  once. Otherwise the computer has to be off or its chunk unloaded.
- Look at the target first and do not overwrite files the user changed in game.
- Pasting into `edit` drops everything after about 1,023 lines, because each line is a
  signal and the queue holds 1,024. The file itself has no such limit, so there is no
  need to split scripts.

Do not commit personal paths, server addresses or world data. Commit only when the
user asks.
