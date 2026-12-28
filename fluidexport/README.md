# fluidexport

Moves an exact amount of a fluid from an AE2 network into a GregTech Super Tank or
Quantum Tank.

- Fuzzy search over every fluid in the network. Gaps and typos are fine:
  `sulacid` finds Sulfuric Acid and `oxgyen` finds Oxygen.
- Amounts like `144`, `1,000` or `2.5m`, exact to the liter.
- Warns when the tank already contains a fluid. The same fluid can be added on
  top, a different fluid is refused.
- Refuses to start if the tank is locked to another fluid, lacks room, or voids
  fluid.
- Optional fast mode for large amounts, using an ME Fluid Export Bus.

Written for GTNH 2.9.0, and checked against the mod sources of 2.9.0 and 2.9.3.

## Setup

![Basic setup](scenes/basic.png)

These four must sit in a straight line, each touching the next:

    [Adapter][ME Dual Interface][Transposer][Super Tank]

| Block | Notes |
|---|---|
| ME Dual Interface | The full block, not the panel. Needs power, a channel, and at least one unconfigured fluid slot. |
| Transposer | Touches both the interface and the tank. |
| Super Tank | Its output must be facing away from the transposer (any other side works). Turn auto-output and voiding off. |
| Adapter | Touches the interface. |
| Computer | OpenOS, a graphics card, a screen and a keyboard. Tier 2 is enough, the pictures show tier 3. |

Join the computer, adapter and transposer with OpenComputers cable. No adapter is
needed on the ME Controller or on the tank.

### Fast mode (optional)

![Fast mode setup](scenes/fast-mode.png)

A transposer is slow (2,560 L/s for the one available in 2.9). For exports over
192,000 L the script can let an export bus move the bulk, then finish the exact
remainder with the transposer. Add:

- An ME Fluid Export Bus facing the tank, with the tank's output facing away from
  the bus. It needs a channel. Leave its slots empty, the script fills them in.
- Up to 4 Acceleration Cards in the bus. For Hyper-Acceleration or Superluminal
  cards, raise `busMaxStep` at the top of the script first.
- A second adapter touching the ME cable block that holds the bus, joined to the
  OpenComputers cable.

| Amount | Transposer only | With 4 Acceleration Cards |
|---|---|---|
| 1,000,000 L | 6.5 min | about 2 min |
| 16,000,000 L | 1 h 45 min | about 3.5 min |

The fast mode times come from a simulation.

## Installation

Download it with `wget` (Internet Card required):

    wget https://raw.githubusercontent.com/grsan45/OC-Scripts/main/fluidexport/fluidexport.lua /home/fluidexport.lua

Use `wget -f` to update an existing copy. The
[main README](../README.md#installing-a-script) lists ways to install it without an
Internet Card. This script is too long to paste.

## Usage

    fluidexport         start the UI
    fluidexport diag    show what the script detects

| Key | Action |
|---|---|
| Typing | Search, or enter the amount |
| Up / Down, Page Up / Page Down, mouse | Select a fluid |
| Enter | Continue |
| Tab | Refresh the list, or go back from the amount screen |
| C | Cancel a running export |
| Ctrl+Q | Quit |

Detection is automatic. If several interfaces, transposers, tanks or export buses
are connected, the script says which setting to fill in under `CONFIG` at the top
of the file.

## Good to know

> [!NOTE]
> - The interface briefly pulls out more than you asked for, and the rest goes back
>   into the network when the export ends. **The ME system must be able to accept the
>   returned fluid**, so leave some free space for it. Otherwise the fluid stays in the
>   interface until there is room.
> - **If the computer loses power while the export bus is running, the bus keeps
>   filling the tank.** Running `fluidexport` again turns it off.
> - The export bus GUI can still show a fluid after the script cleared the slot. That
>   is a display bug in the game. Check whether the tank level is still rising.

## Troubleshooting

Run `fluidexport diag` first. It should say `Setup: OK`.

| Message | Check |
|---|---|
| the tank is not accepting the fluid | The tank's output face points at the transposer, or a cover blocks it. |
| the ME network stopped supplying the fluid | The interface has power and a channel. |
| something else is draining the tank | Auto-output is on, or a pipe is connected. |
| all 6 fluid slots are configured | Clear at least one fluid slot of the interface. |
