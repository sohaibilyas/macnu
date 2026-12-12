<p align="center">
  <img src="src-tauri/icons/macnu-logo.png" width="144" alt="Macnu macOS menu bar launcher icon">
</p>

# Macnu

**Search, open, and run macOS menu bar actions from the keyboard.**

Macnu is a fast macOS menu bar manager and keyboard command launcher for
crowded menu bars. Search apps, system status items, and saved menu commands by
name, open their original menus and popovers, run supported commands without
reaching for the mouse, and reach items hidden behind a MacBook notch. Macnu
works on the display you are using, including multi-monitor Mac setups.

## Features

- Search menu bar apps and system status items from one palette.
- Choose a list or compact icon grid in Settings → General → Menu layout.
- Reopen a pinned app after quitting it, without searching through Applications.
- Read CPU, memory, temperature, and network measurements below an app’s name when it exposes them.
- Open each item's original menu or popover without moving icons.
- Press Tab to search exposed standard menu actions without opening the native menu. Right Arrow also opens Actions in list view.
- Find hidden menu bar icons behind the MacBook notch or crowded app menus.
- Launch Macnu on the active display with a customizable keyboard shortcut.
- Pin menu bar icons so they appear first before you type, without changing fuzzy-search relevance, and add local aliases to items Macnu can identify reliably.
- Assign direct global shortcuts to identifiable menu bar items, including third-party apps with a unique app-and-menu-label match.
- Use Smart ordering to bring frequently and recently opened items forward on each display.
- Switch between Smart, menu bar, and alphabetical ordering or reset local usage history at any time.
- Pin supported commands inside each app’s Actions view so those actions appear first there before you type.
- Hide noisy items from Macnu search without deleting their pins, aliases, or shortcuts, then restore hidden items from Settings.
- Cache discovered items and refresh the menu bar catalog in the background.
- Match macOS light mode, dark mode, or the current system appearance.
- Start Macnu at login and keep the launcher available from the menu bar.

Macnu supports macOS 14 Sonoma or newer on Apple silicon and Intel Macs.

## Download and licenses

[Download the latest signed and notarized Macnu DMG from GitHub Releases](https://github.com/sohaibilyas/macnu/releases/latest).

Macnu offers two license options:

- [Personal License](https://qoest.lemonsqueezy.com/checkout/buy/12e893f2-c4df-423e-b2b1-b6b7f24bd07d?enabled=2046255) for personal, noncommercial use on up to two Macs.
- [Business License](https://qoest.lemonsqueezy.com/checkout/buy/fc6c40ec-376e-4fc5-806b-830a56ab3790?enabled=2046262) for work or company use on up to two Macs per seat.

## Using Macnu

Click the Macnu menu bar icon or press **Command + Semicolon**.

1. Type to search menu bar icons.
2. Use the arrow keys to select a result.
3. Press Enter to open an item.
4. Press Tab to browse an item's standard menu actions. In list view, Right Arrow does the same; in grid view, the arrow keys move between icons.
5. In Actions, press Enter to run a command, use its pin or Command + P to pin or unpin it, or press Left Arrow to return. Pinned actions appear first while the Actions search is empty.
6. Use the pin beside a main icon, or press Command + P, to keep it at the top before searching. Use the three-dot menu for aliases, visibility, and direct shortcuts.
7. Press Escape, use the shortcut again, or click elsewhere to close Macnu.

Macnu never clicks a status item merely to discover its actions. Apps that
build commands only after a click, including custom popovers, use the original
menu fallback instead.

Direct shortcuts support both app-provided identifiers and unique menu-label
matches. Before opening a label-based shortcut, Macnu checks the selected app's
current menu items. If the app renames that item or exposes indistinguishable
duplicates, the shortcut stops rather than opening another icon. Select the
current item in Macnu to update its shortcut.

Settings lets you change the launcher shortcut and appearance, choose how
results are ordered, control per-display personalization, manage pinned actions
and hidden search items, enable Start at Login, manage your license, and check
for updates.

### Pinned apps and status previews

Pin an app while it is running to keep it available after you quit it. Existing
pins gain this support the next time you open Macnu with those apps running.
Select a dimmed **Not running** icon to reopen the app. Keep it selected and
Macnu will open its menu once it appears. If you move away or close the palette,
Macnu leaves the menu alone. Apps that take longer to start may need a Refresh.

Reopening requires an installed app with a known bundle identifier. System
controls and items without an app identity do not support it. A running app
without an available menu shows **Menu unavailable**; an uninstalled app shows
**Not installed** and you can unpin it.

Status previews show measurements supplied by the app, refreshed with the menu
catalog. You can search that text or hover over a result to read a truncated
preview. Apps without exposed measurements keep their existing labels.

## Permissions and privacy

Macnu needs Accessibility permission to discover menu bar items by name and
open the item you select. Screen Recording permission is optional. It lets
Macnu capture menu bar artwork; without it, Macnu uses application icons or a
neutral fallback.

When you open Actions, Macnu briefly inspects only the selected status item. It
caches command names and descriptive menu paths for a short time, never raw
Accessibility objects. Before running any action, including a pinned action or
its direct shortcut, Macnu resolves the current status item and reads its live
menu again. It runs the command only when the saved identifier and path match
one enabled live command. Macnu refuses the request if the item is missing, the
command changed, the match is ambiguous, or the command is disabled.

Macnu processes the menu bar catalog and captured artwork on your Mac. The
official app contacts the licensing service when you activate a license and
periodically validates it. With automatic update checks enabled, it checks
GitHub about 30 seconds after launch and hourly after a successful check,
even with Settings closed. Opening Updates also checks if the last successful
check is over a minute old and no update is already known. After sleep, it checks within 30 seconds if
overdue. Failed checks retry after 5 minutes, then 15 minutes, then hourly.

Turn automatic checks off in Settings → Updates if you prefer manual checks.
When a release is available, select **Update** in the search palette and
choose **Download and Restart**. You can also enable **Install updates
automatically** in Settings → Updates. This is off by default. With it on,
Macnu downloads verified updates after two minutes of inactivity with the
palette and Settings closed. Macnu checks again for activity before installing
and restarting itself. Turning off automatic checks also turns off automatic
installation. Source builds do not contact the official update feed.

Aliases, pins, hidden-search state, pinned actions, direct shortcuts, and Smart
ordering history stay in Macnu's local app data. Pinned actions contain
the parent item identity and command path needed to find the command again. You
can clear usage history, unpin actions, and restore hidden items from
Settings.

For app reopening, Macnu also stores each pinned app’s name and bundle
identifier on your Mac. It gets installed-app icons and running state from
macOS. You choose when to reopen an app.

## Build from source

You need macOS 14 or newer, Node.js, Rust, Cargo, and Xcode Command Line Tools.

Install dependencies and start the development build:

```sh
npm install
npm run tauri dev
```

Build a local source bundle:

```sh
npm run build:app
```

Macnu writes the app bundle under
`src-tauri/target/release/bundle/macos`. Source builds use a local ad hoc
signature, do not require a paid license, and cannot use the official update
channel. Do not distribute a source build as an official Macnu release.

For local UI comparison with the License and Updates panels visible, run
`npm run build:preview`. This source build needs no license and labels Settings
as **UI Preview**. Those two panels use sample responses; license actions and
update installation never reach the native services. Other app features work
normally. The preview uses a local ad hoc signature and skips notarization.

Run the main verification commands:

```sh
npm run build
npm run test:ui
npm run test:rust:source
swift test --package-path src-tauri/native
npm --prefix services/lemon-webhook run check
```

The optional browser regression test uses mocked macOS responses and requires
Playwright. With the Vite development server running, run
`node scripts/test-menu-hub.mjs`. Set `MACNU_PLAYWRIGHT_MODULE` or
`MACNU_CHROME_PATH` if your test runtime provides them outside the project.

## Official releases

GitHub Releases hosts the official universal macOS downloads. Macnu’s developer
signs each customer build with Developer ID, and Apple notarizes it. Macnu
verifies the updater archive signature, downloaded archive, bundle identity,
version, architectures, and Apple notarization before it installs an update.

The maintainer keeps signing credentials and private publication instructions
outside this repository.

## License

The [PolyForm Noncommercial License 1.0.0](LICENSE) covers the Macnu source
code. You may use, modify, and share the source for personal and other
noncommercial purposes. Commercial use requires a separate license from the
copyright holder.
