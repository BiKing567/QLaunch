# 🚀 QLaunch (BiKing567 Maintenance Fork)

[English](README_EN.md) | [简体中文](readme.md)

<div align="center">
  <img src="web/icons/qlaunchpad-512.png" width="128" alt="QLaunch">
</div>

---

<p align="center">
  A clean, high-performance macOS Launchpad replacement. Designer-grade high-fidelity icon rendering, 120Hz high refresh rate, liquid glass styling, and silky smooth transition animations.
</p>

<p align="center">
  <b>This branch is based on <a href="https://github.com/qzrzz/QLaunch">qzrzz/QLaunch</a>, featuring deep refactorings and optimizations for trackpad gestures, animation continuity, and stability.</b>
</p>

- 📦 **Download Latest Release**: [BiKing567/QLaunch Releases (V1.6)](https://github.com/BiKing567/QLaunch/releases)
- 🏠 **Original Project Homepage**: [https://qzrzz.com/QLaunch/](https://qzrzz.com/QLaunch/)
- 🔗 **Original Project Repository**: [https://github.com/qzrzz/QLaunch](https://github.com/qzrzz/QLaunch)

<table>
  <tr>
    <td><img src="web/assets/s1.png" alt="QLaunch" width="100%"></td>
    <td><img src="web/assets/s2.png" alt="QLaunch" width="100%"></td>
  </tr>
</table>

## 🌟 Key Improvements & Features in this Fork

Built upon the excellent foundation of the original QLaunch, this fork deeply addresses multi-finger trackpad gestures, micro-interaction animation details, and system compatibility:

### ✨ Centered Half-Screen Mode, Grid Controls, Scaling & Blur Improvements (V1.6)
- **macOS 26+ Required**: QLaunch V1.6 requires macOS 26 or later.
- **Centered Half-Screen Mode**: Switch from the full-screen overlay to a centered rounded panel on the screen with the pointer. Use automatic sizing or adjust the width and height, and drag panel edges or corners for proportional resizing. The panel supports separate paging and a vertical icon grid.
- **Configurable Rows, Columns & Icon Size**: Choose 4–10 columns and 2–6 rows. The default is a 7 × 3 grid with 80pt icons. Icon size is adjustable from 48pt to 128pt and adapts to the available panel space.
- **Independent Canvas & Zoom**: In half-screen mode, choose separate pages or the infinite canvas. The canvas supports zoom from 12% to 800% and panning, with layout preserved separately for each page or canvas.
- **Background Blur & Transition Improvements**: Adjust background blur live in Settings from 0 to 100 (default 44). Window resizing and scrolling show cleaner transitions around panel edges and through blur.

### 🚀 Drag to Dock, Headless Mole Uninstall, Independent Bundle ID & Menubar Focus Fix (V1.5.3)
- **Drag Icons Directly to macOS Dock**: Drag Launchpad app icons straight onto the system Dock with a continuous proximity shrink ramp matching the user's actual Dock tile size, cursor-centered handoff, smooth scale-up fly-back on cancel, and guards for side-edge paging, multi-monitor boundaries, and panel levels.
- **Right-Click App Uninstall with Headless Mole CLI**: Added an in-app SwiftUI sheet that previews leftover files and freed space via Mole dry-run, enforces exact-path verification against duplicate-name misdeletes, executes `mo uninstall` headlessly in a hidden PTY (moving files to Trash by default), falls back safely to native Trash when Mole is absent, and adds a Mole CLI version check & updater row in Settings → Applications.
- **Independent Bundle ID & Code Signature Integrity**: Switched to independent bundle identifier `com.biking567.qlaunch` with one-time legacy preference and self-icon migration, and stopped writing Finder `Icon\r` into the signed `.app` bundle so macOS TCC permissions persist cleanly.
- **App Rename/Notes, Appearance Sizes & Faster Search**: Added custom app rename and notes, Small/Medium/Large app label and search field size options, faster search matching, and disk catalog snapshot reuse.
- **Standard Main Menu & Foreground Focus Restoration (PR #1)**: Installed standard `NSApp.mainMenu` (Show/Hide, Settings `⌘,`, Quit `⌘Q`) and automatically restored focus to the previous frontmost application after dismissing Launchpad or closing Settings.

### ⚡ Batched Metal Rendering, Gesture Fixes & Custom Icon Hot-Switching (V1.5.2)
- **Metal Rendering & Memory Pipeline Overhaul**: Introduced chunked 2D texture arrays for batched icon draws, hidden-state main swapchain release, purgeable icon textures, and framebuffer compression; unified single-track folder depth blur, multi-display refresh-rate tracking, serial icon rasterization, and bounded LRU caches.
- **Trackpad Gesture & Interaction Fixes**: Fixed fast two-finger trackpad paging wrap-around, momentum preemption, and diagonal axis lock; prevented three-finger drag from accidentally triggering four-finger pinch, and fixed custom pagination animation hit-testing and Settings window focus.
- **Adaptive Custom Icon Contrast & Instant Hot-Switching**: Added luminance/chroma contrast analysis for transparent custom icons to prevent dark/light plate blending; eliminated lazy staging decode and multi-layer cache invalidation gaps so changing, pasting, or resetting custom icons (including folder previews) takes effect immediately without restarting.
- **Layout Import/Export & Verification Hardening**: Improved layout import/export format handling, removed unused Sparkle bundling overhead, and added end-to-end custom icon & GPU texture readback tests.

### 🛠️ Folder Lifecycle Stability, Thumbnail Handover & CLI Custom Paging Fixes (V1.5.1)
- **Folder Exit & Reopen Lifecycle Fixes**: Fixed page-flip freezes and unresponsive clicks when dismissing Launchpad directly from an open folder and reopening, backed by a sustained low-frequency redraw retry gate until a root frame actually presents.
- **Hardened Anti-Misclick Lock & Infinite Canvas Restore**: Blocked context menus, held page-indicator scrubs, and arrow/Return key launches while folder-close input lock is active; preserved updated Infinite Canvas pan/zoom after normal folder closes and fixed Space-drag page pan release inside folders.
- **Per-Slot Foreground Thumbnail Ownership & Deduplication**: Handover frames assign each 9-grid slot cleanly between native layers and Metal fallback to prevent blank frames or double-draws, while removing duplicate slot-map rebuilds.
- **CLI Custom Paging & Release Feed Hardening**: Preserved `paginationType` and custom pages across CLI export, import, and pre-import backups, rejected missing/null `items`, deterministically healed legacy duplicate page IDs, and tightened Sparkle 2 XPath signature verification.

### 🚀 Custom Paging Layout, Native Glass Refactor & Comprehensive Animation Polish (V1.5.0)
- **Custom Paging Layout**: Full overhaul of page and icon grid layout with free-form multi-page arrangement, edge-dwell tentative page creation, and automatic pruning of empty pages when the last icon is moved out.
- **Native Glass Blur Refactor (Quality-First)**: Fixed thumbnail blurring and layer inversion in shared glass effect containers; streamlined batch containers with outer-layer sink transforms and eliminated per-frame redundant property rewrites.
- **Folder Close Input Lock & Zero-Flash Handover**: Strict input lock held during folder close until the settled desktop frame is confirmed presented on screen by Metal, cleanly swallowing accidental clicks; atomically deferred layer dismissals after GPU encoding commits to eliminate 1-frame blank flashes.
- **Stable Drag Release Target & Seamless Empty Page Pruning**: Drag release trajectories are now rock-solidly anchored to destination grid cells instead of chasing live interpolation slots, eliminating trajectory wobbles; smoothly synchronized viewport offsets and slot shifts on empty page pruning to prevent any visual jumps.

### ✨ Liquid Glass Optimization for macOS 26 (V1.4.2)
- Optimized the Liquid Glass effect on macOS 26.

### 🎨 Custom App Icons, QLaunch Self-Icon Presets & Folder Transition Polish (V1.4.1)
- **6-Page Settings Redesign & Custom App Icon Management**: Reorganized the Settings window into 6 clean sidebar sections and added a dedicated Icon Management page to customize individual app icons or restore defaults at any time.
- **Adaptive QLaunch App Icon Presets**: Added built-in QLaunch self-icon customization with 3 crafted presets (Default, System Apps Style, and Classic Launchpad Rocket) plus custom image support. Built-in presets feature G2 continuous superellipse squircle corners, native drop shadows, and automatic Dark/Light mode adaptation.
- **Refined Dark Mode Folder Mask & Seamless Thumbnail Handover**: Lightened the background folder sunken baseplate mask in Dark Mode for cleaner contrast, synchronized live 9-grid thumbnail opacity with the frosted glass fade curve during folder open/close transitions to eliminate abrupt jumps, and fixed stale thumbnail caching across theme switches.

### 🚀 Live Dark/Light Mode Icon Hot-Switching & Folder Boost (V1.4.0)
- **Live Dark/Light Mode Icon Hot-Switching**: Real-time appearance tracking with an 180ms smooth bidirectional crossfade between dark and light icon variants, eliminating blank icon flashes during theme changes.
- **Major Folder Open/Close Performance Boost**: Cached sunk baseplates, shadows, and 9-grid mini-icons into unified GPU textures, dropping open/close frame intervals with 8 background folders from 25ms down to ~7ms.
- **Eliminated Folder Exit Flickering & Transition Hitches**: Corrected transition settlement timing to dismiss the depth backdrop atomically on the settle frame; streamlined resource prewarming during transitions.
- **Refined Light Mode Folder Plate Visuals**: Enhanced the white frosted glass baseplate mask and border contrast for background folders when opened in light mode.

### ⚡️ Multi-Page Folder Rendering & Transition Hotfix (V1.3.3)
- **Active-Page Transition Isolation**: Fixed an issue where open/close animations drew icons across all pages simultaneously, causing off-page icons to fly across the screen. Transitions now strictly animate the active page; closing from page > 0 smoothly collapses active items to center and crossfades the 9 root mini-icons during the latter half of collapse.
- **Hardware GPU Scissor Viewport Clipping**: Applied hardware-level GPU scissor clipping to normal open folder icons and text labels matching the card boundary, completely preventing icons and captions from bleeding outside the frosted glass card during horizontal paging.
- **Page Indicator Bottom Clearance**: Dynamically allocated dedicated bottom bar clearance for multi-page folders, eliminating overlap between page 1 bottom-row labels and the page indicator capsule.
- **Markdown Update Notes Dialog**: Adapted update checking and new version prompt dialogs to a native, beautifully rendered Markdown reader view with dynamic app icon styling.

### ⚡️ Quality Mode Folder Launch Dismissal Fix (V1.3.2)
- **Backdrop Lingering Fix**: Fixed an issue in Quality mode where launching an app from an open folder caused the depth blur background icons to be rebaked mid-dismissal, lingering on screen until window hide. Dismissal now halts backdrop reconstruction, synchronizes depth layer and plate fade-out with the desktop background, and cleans up cleanly upon completion.

### ⚡️ Folder Renaming Text Cache Hotfix (V1.3.1)
- **Text Atlas Cache Invalidation**: Hotfix for the issue where in-place folder renaming did not immediately refresh the text label under the folder icon on the root grid. The actual displayed name is now part of the text atlas signature comparison, instantly updating the label when exiting the folder.

### 🌌 Folder Depth Blur Transition & Interaction Refactoring (V1.3.0)
- **iOS-Grade 3D Depth Backdrop Blur**: Opening a folder smoothly sinks the root grid icons and plates into a 3D depth backdrop accompanied by progressive Gaussian blur and gentle ambient dimming. The blur exclusively targets application layers, keeping the underlying desktop wallpaper crisp and clean.
- **Midpoint Crossfade Title Handover**: During folder open/close transitions, the title smoothly interpolates in position and scale between the grid label and the expanded header card, seamlessly crossfading at 50% midpoint to eliminate abrupt jumps.
- **Native In-Place Title Editing**: Clicking the expanded folder title activates native inline text editing with auto-selection, Enter to confirm, and auto-save on blur for an effortless renaming experience.
- **Independent Glass Plates & CALayer 9-Grid**: Each folder now lives in its own native frosted glass container, completely eliminating liquid melting blobs and ghosting between adjacent folders. The 9-grid preview icons run on an independent CALayer architecture with enlarged crisp icons and zero CPU texture baking overhead.
- **Precision Drag Sorting & Grouping**: Introduced a 0.25s settle threshold to cleanly differentiate between grid reordering and folder creation, resolving jitter, false grouping, and edge-icon collision misses. Dragged folders and icons now stay on a dedicated topmost overlay without getting clipped or obscured by neighboring icons.
- **Deep Architecture Pruning & Dark Aesthetics**: Fully purged legacy offscreen GPU folder texture caches, significantly lowering memory footprint; unified pure dark styling and removed obsolete assets and unreferenced localizations.

### 🪟 Native Liquid Glass Folders & Icon Sizing (V1.2.0)
- **Native macOS Liquid Glass Folders**: Rebuilt using system `NSGlassEffectView` & `NSGlassEffectContainerView` hybrid architecture, delivering authentic optical refraction and continuous curvature frosted glass aesthetics.
- **5-Tier Icon Size Slider**: Fully decoupled icon dimensions from grid layouts, offering a 5-step discrete slider from 64pt to 192pt with safety bounds clamping for small screens.
- **Show Dock in Launchpad**: Window level accurately positioned under system Dock with automatic multi-screen safe insets adaptation and seamless drag collision handling.
- **Zero-Churn Rendering Performance**: Eliminated redundant Metal offscreen folder baking; introduced 32pt quantized preview caching and active working set protection to eradicate cache thrashing across massive canvas setups.

### 🖐️ Native Multi-Finger Gestures & System Conflict Prevention
- **System Launchpad & Spotlight Preemption Blocked**: Intercepts and overrides macOS system-level Spotlight FluidGesture and global Launchpad gestures, completely fixing issues where native Spotlight or the system Launchpad would pop up alongside QLaunch during four-finger pinches.
- **Conflict-Free Exit Gesture**: Supports natural spread-out gesture to dismiss when presented, resolving conflicts with macOS "Show Desktop"; optimizes pinch-in logic to avoid false triggers.
- **Smooth Interruption & Dynamic Takeover**: Eliminates dropped gestures during finishing animations. Starting a new pinch while a prior gesture is finishing immediately takes over interaction, making rapid continuous gestures responsive and lag-free.
- **Sleep & Wake Recovery**: Automatically reconnects trackpad and hot corner event listeners after system wake-from-sleep, preventing gesture listener drops after extended sleep.

### 🎬 Animation & Visual Polish
- **Flicker-Free Cancellation**: Thoroughly fixes a visual bug where cancelling an interactive presentation caused content to flash at 100% brightness right before the window was hidden (verified across all 5 animation styles: Fly, Classic, Zoom, Fade, and None).
- **Natural Animation Rhythm**: Resolves double-easing acceleration bugs, restoring natural, silky-smooth native transitions.
- **Strictly Follows User Preferences**: Trackpad entrance/exit animations strictly follow the selected animation style in settings (Fly, Classic, Zoom, Fade, None), removing forced default fly-in behavior.
- **Double-Trigger Prevention**: Fixes rare stutter caused by duplicate animation triggers during pinch-to-open.

### 🔄 Standalone Updates & Refined UI
- **Direct GitHub Releases Update Checker**: Checks for new versions directly via GitHub Releases API, with both silent background checks and manual check dialogs.
- **Redesigned About Entry**: GitHub row features a native card row and pop-up menu for quick navigation to both the upstream author repository and this maintenance fork.

---

## A Note from the Original Author

I have always loved the full-screen icon grid aesthetic of Launchpad. After macOS started neglecting it, I searched for alternatives, but none truly met expectations.

Some were unpolished, others bloated with too many features that ruined the core experience. LaunchNext felt laggy, while LaunchOS, though feature-rich, occasionally stuttered and suffered from blurry icons.

So I decided to create a Launchpad that is smooth, razor-sharp, simple, and delightful.

That is QLaunch.

## Features

- Native Metal rendering
- Designer-grade high-fidelity icon display
- Multiple transition animation styles (Fly, Classic, Zoom, Fade, None)
- Pinyin & fuzzy app search
- Native trackpad multi-finger gestures & hot corner triggers
- App folders support

## Performance

QLaunch strives for designer-grade icon quality and instantaneous responsiveness. Display P3 16-bit high-precision icons are rendered with precision. Since maximum fidelity uses more memory, three performance profiles are available:

| Profile | 😍 Quality First | 😀 Performance First | 🙂 Low Memory |
| --- | --- | --- | --- |
| Icon Textures | float16 4× supersampling | RGBA8 2× supersampling | RGBA8 2× supersampling |
| Screen Buffers | float16 ×3 | bgra8Unorm ×3 | bgra8Unorm ×2 |
| Text Atlas | 2048px float16 | 2048px RGBA8 | RGBA8 |
| Page Resident | All pages | All pages | Current page ±1 |

## Building & Development

Requires Xcode, macOS 26+ SDK, and Bun / Deno:

```sh
bun install
bun run dev               # Build Debug .app and run in foreground
bun run debug             # Build Debug .app and open with Instruments
bun run debug -- --record # Same as above, recording directly with xctrace Time Profiler
bun run build             # Build Release .app, DMG, ZIP (no publish)
bun run release           # Sign, notarize, and publish via QRls
bun run clean             # Clean build artifacts
bun run check             # Validate Swift Package structure
bun run layout:export     # Export current icon grid order / folders / hidden list as JSON
bun run layout:import     # Import layout JSON (default merge; test with --dry-run --strict)
bun run layout:validate   # Validate layout JSON schema
```

### Architecture

```
AppDelegate          NSPanel lifecycle, hotkeys, status bar, gesture dispatch, fade presentation
LaunchpadContainer   Background + Metal grid + SwiftUI overlay
DesktopBackground    CIGaussianBlur dynamic wallpaper
LaunchpadMetalView   Instanced icon/label rendering, DisplayLink animation, page turning
AppStore             Catalog scan, search, pagination state machine, presentation state
Updater              GitHub Releases update checks and notifications
```

### Website

Product website is located in `web/` (Vite + React + TypeScript, multilingual SEO, builds to `docs/` for GitHub Pages).

```sh
cd web
bun install
bun run dev               # Local preview
bun run build             # Build and sync to ../docs (en + zh-Hans)
```

See [web/README.md](web/README.md) for details.
