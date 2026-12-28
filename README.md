# OpenComputers scripts for GT New Horizons

OpenComputers (OpenOS) scripts written for a GT New Horizons 2.9 playthrough.
Each script has its own folder with setup instructions and pictures of a working
in-game setup.

| Script | What it does |
|---|---|
| [fluidexport](fluidexport/) | Moves an exact amount of a fluid from an AE2 network into a Super Tank, with fuzzy search. |

## Installing a script

Download it on the OpenComputers computer with `wget` (Internet Card required). Each
script's README has the exact command, which looks like this:

    wget https://raw.githubusercontent.com/grsan45/OC-Scripts/main/<script>/<script>.lua /home/<script>.lua

To update a script, run the same command with `wget -f`, which overwrites the old file
and any settings you changed in it.

Without an Internet Card:

- **With access to the world folder** (single-player or your own server): copy the
  file to `<world>/opencomputers/<hard disk address>/home/`. Hover over the hard disk
  with advanced tooltips (F3+H) to see its address.
- **By pasting:** run `edit /home/<script>.lua` and paste with Insert or a middle
  click. Scripts longer than about 1,000 lines get cut off when pasted.

## License

The scripts are licensed under the [GNU GPL v3](LICENSE). The pictures contain
textures from the mods and from the
[Modernity](https://github.com/ModernityGTNH/Modernity-GTNH) resource pack, which
belong to their authors and keep their own licenses.
