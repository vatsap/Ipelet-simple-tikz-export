# Simple TikZ Export for Ipe

A lightweight Ipe ipelet for exporting drawings as plain, editable TikZ code.

This is not intended to be a perfect one-to-one replacement for Ipe output or the original `ipe2tikz` exporter. The goal is a simpler TikZ file that is easy to read, edit, and paste into a LaTeX document.

## Features

- Exports visible Ipe objects to a regular `tikzpicture`.
- Uses `bp` units to match Ipe/PDF coordinates.
- Optional standalone LaTeX output.
- Optional `figure` wrapper.
- Optional conversion of colors to nearest `xcolor` `svgnames`.
- Optional TikZ styles for Ipe marker nodes and standard Ipe pen widths.
- Optional inclusion of those style definitions in the exported file.
- Built-in Ipe marks such as `disk`, `fdisk`, `box`, `square`, `fsquare`, and `cross` are exported as simple TikZ nodes or paths.

## Installation

Copy the ipelet file to your Ipe ipelets directory, for example:

```text
~/.ipe/ipelets/simple_tikz_export.lua
```

Restart Ipe afterwards.

For the keyboard shortcut to work, the file should be installed as:

```text
simple_tikz_export.lua
```

because Ipe shortcut action names depend on the ipelet filename.

## Usage

In Ipe, open:

```text
Ipelets -> Simple TikZ export -> Export to File
```

Then choose the export options.

Useful options:

- **Wrap in figure environment**: wraps the `tikzpicture` in `figure`.
- **Convert colors to nearest xcolor svgnames**: replaces RGB colors by approximate SVG color names when possible.
- **Apply object transformations to coordinates**: bakes transformations into coordinates instead of emitting TikZ transforms.
- **Use TikZ styles for nodes and line widths**: emits compact style-based TikZ code.
- **Include style definitions in exported file**: include `\tikzset{...}` definitions; turn this off if your main LaTeX document already defines them.

## Notes and limitations

This exporter intentionally favors simple, editable TikZ over perfect visual fidelity.

Known limitations:

- Some Ipe features may be ignored or approximated.
- Arrow styles are simplified.
- SVG color conversion is approximate. If a color is matched only roughly, the exporter may add a LaTeX comment warning about the approximation.

## Minimal LaTeX setup

For ordinary output:

```tex
\usepackage{tikz}
```

If SVG color names are used:

```tex
\usepackage[svgnames]{xcolor}
\usepackage{tikz}
```

## Acknowledgement

This project was originally inspired by and partially based on ipe2tikz:
https://github.com/QBobWatson/ipe2tikz
