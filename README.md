# Lifebloom Wheelchair

A targettable, [Clique](https://www.curseforge.com/wow/addons/clique)-compatible self-HoT frame for Restoration Druids.

Lifebloom Wheelchair shows a compact frame tracking your own heal-over-time (HoT) buffs on whatever unit you choose (yourself by default). The frame is a real secure unit button, so you can click it to target, open the unit menu, or fire click-cast bindings — handy for keeping Lifebloom rolling on yourself without a full raid frame setup.

## Features

- **Tracks your HoTs** — Lifebloom, Regrowth, Rejuvenation, Rejuvenation (Germination), and Wild Growth. Each icon shows an inverted cooldown swipe and a duration countdown.
- **Germination-aware** — correctly detects Rejuvenation (Germination) via its talent, since its aura ID differs from the talent that grants it.
- **Only shows what you can cast** — buffs you don't know (untalented) are hidden from the frame. You can still mark them as trackable ahead of time; they appear automatically once learned.
- **Drag-to-reorder** — drag the buff icons in the config pane to set the order they appear on the frame.
- **Configurable rows** — set a maximum number of icons per row; extra icons wrap to centered rows below.
- **Low-duration warnings** — duration text turns red when a HoT is about to expire, and an optional sound plays before Lifebloom drops.
- **Glow alerts** — optional frame glow when you have no Lifebloom out, and/or while Lifebloom is in its expiry-warning window.
- **Combat-safe** — uses only non-secret aura data during combat. The config pane can't be opened in combat and auto-closes when combat starts.
- **Click-casting** — registers with Clique and the standard click-cast frame list.

## Installation

1. Download or clone this repository.
2. Copy the `LifebloomWheelchair` folder into your WoW AddOns directory:
   `World of Warcraft/_retail_/Interface/AddOns/`
3. Restart WoW or run `/reload`. Make sure the addon is enabled at the character select AddOns screen.

The addon is gated to the **Restoration Druid** specialization.

## Usage

Type `/lbw` to open the configuration pane (out of combat).

- **Left-click** the frame to target the watched unit.
- **Right-click** to open the unit menu.
- **Drag** the frame to move it (when unlocked).

### Config pane

The pane lets you:

- Choose the watched unit.
- Set the expire-warning sound and timing.
- Adjust the red low-duration threshold.
- Scale the frame.
- Set the maximum icons per row.
- Toggle which buffs are **trackable** (click an icon) and **reorder** them (drag an icon).

## Slash commands

| Command | Description |
| --- | --- |
| `/lbw` | Toggle the config pane (out of combat). |
| `/lbw unit <name>` | Watch a specific unit by name; `player`/`self`/blank watches yourself. |
| `/lbw lock` | Toggle frame lock (movement). |
| `/lbw scale <0.5-3.0>` | Set the frame scale. |
| `/lbw glow` | Toggle the glow when you have no Lifebloom out. |
| `/lbw glowexpire` | Toggle the glow while Lifebloom is expiring. |
| `/lbw sound` | Toggle the expire-warning sound. |
| `/lbw warn <1-30>` | Seconds before expiry to warn / turn Lifebloom text red. |
| `/lbw red <1-30>` | Seconds before expiry the other HoTs' text turns red. |
| `/lbw testsound` | Play the current warning sound. |
| `/lbw reset` | Reset the frame position. |
| `/lbw status` | Print current state for troubleshooting. |
| `/lbw debug` | Toggle debug output. |

## Requirements

- World of Warcraft Retail (interface 120007).
- Bundled libraries: LibStub, LibCustomGlow-1.0.

## License

Personal project — use and modify freely.
