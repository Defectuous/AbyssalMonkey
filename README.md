# AbyssalMonkey (v2.1)
The original code this is based on is Kwevin from the isxGames discord. The original name of this was abyss.iss.
v2.x is a rewrite with an LGUI2 window and a per-character XML config.

This currently only works with a passive fit.
The fit.txt file shows the fit I recommend using, including implants.

## Install
1. Download the current version.
2. Make a folder in `\InnerSpace\Scripts\` called `AbyssalMonkey`.
3. Copy `AbyssalMonkey.iss` and `AbyssalMonkey_UI.json` into that folder (they must be in the same folder).
4. In the InnerSpace console type `run AbyssalMonkey`. To end it: `end AbyssalMonkey` (or close the window while idle).

## Setup (in the window)
- Make in-system bookmarks for your home station and your abyssal filament spot, then press **Refresh Bookmarks** and pick them.
- Press **Refresh Items** to fill the filament / ammo / drone / booster lists from your cargo and station hangar.
- Module slots are detected automatically from your fitting when the script loads and on **Start**
  (weapon, prop mod, up to two active hardeners). The log shows what was found. **Group all launchers** in-game,
  because the script activates one weapon slot.
- Missile engage range and drone control range are read from the game (skills and modules included)
  after each undock. You can also press **Suggest** while in space. Turret range is left to you.
- Set Max runs (0 = unlimited), HP thresholds and targeting lists, then press **Start**.
- Settings save automatically about a second after you change them, to `<CharacterName>_AM.xml` next to the script.
  Module slots are not saved; they are detected from your fitting each time.
- **Stop** finishes the current run, docks, and then stops. It never leaves the ship idle in space.

## Boosters
ISXEVE cannot read which boosters are active, so the script times them itself.
Pick a booster and its duration in minutes. The script consumes one when the timer has run out
(at the dock, or from cargo right before the filament) and saves the time in the XML.
If you take a booster manually, press **Reset Booster Timer** only if you want the script to dose again right away;
otherwise the stored time is used. If the booster cannot be found, the run continues without it.

## Notes
- Abyssal deadspace cannot be left early. Low HP makes the bot finish the current abyss and then stop.
- After an EVE patch, wait for ISXEVE to be updated before running.
