# wanted

A live wanted list for LEO characters in SA-MP, drawn as an overlay instead of
a wall of chat.

Two servers report their wanted list in completely different ways, and this
handles both from one seam:

| | Horizon Roleplay | Paraiso Roleplay |
|---|---|---|
| how the list arrives | `/wanted` returns a chat listing | the same command toggles a textdraw panel the server keeps updated |
| refresh | the command is re-sent on a timer | nothing is sent after the panel is open |
| what a row carries | name, player id, outstanding charges | name and a wanted level |

The server is detected from its name and the right reader is selected on
connect. On a server neither reader knows, the mod goes quiet rather than
guessing - it will not send a command a server has no answer for.

![The wanted settings window](media/menu.png)

## Install

Drop the contents of the zip into your `moonloader` folder. Everything it
needs is in `lib/` and `resource/`; nothing else has to be installed.

If a file under `lib/akacross/` or `lib/wanted/` is missing or truncated, the
script repairs it from this repository on the next load and reloads itself.

## Commands

| | |
|---|---|
| `/wtd` | settings |
| `/wtd list` | show or hide the overlay |
| `/wtd charges` | the charge menu |
| `/wtd help` | the command list |
| `/wanted` | prints the current list to chat, or falls through to the server |

`ALT + W` toggles the overlay by default. Every bind is rebindable on the
Keybinds tab.

## Settings

Five tabs: **List** (what the list shows, and how it refreshes where that
applies), **Expiry** (how long a suspect lingers after leaving the list),
**Window** (colours, border, padding, anchor, with a live preview),
**Keybinds**, and **Interface**.

The menu and the on-screen list scale independently - the settings window is
read up close, the list is read at a glance from across the screen.

## Notes

The overlay coexists with autobind: while both are loaded this script owns the
list and autobind's copy stands down, and unloading it hands the feature back.

`docs/WANTED_SOURCES.md` documents both servers' formats, including the
captured Paraiso textdraw layout, for anyone adding a third.
