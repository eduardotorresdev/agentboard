# Design

Source of truth for tokens: `Sources/AgentBoard/UI/Theme.swift` (Mac) and `iOS/AgentBoardPhone/Theme.swift` (phone, same hex values, type a step larger). The binding rules live in `CLAUDE.md`; this is the summary.

## Identity: Grafite

- **Dark only.** Near-black planes stacked by lightness: `window` (window, top bar) < `plane` (sidebar) < `canvas`/`sky` (canvas, faint 22pt dot grid in `dot`) < `surface` (cards, panels, dialogs, popovers) < `surfaceDeep` (controls, card headers, wells).
- **Ink:** `ink`, `inkMuted`, `faint`.
- **Accent — blue `#1F5BFF`:** primary actions, focus, selection, running (fill with white text). As text or a small mark on dark, `accentText`. `accentSoft` for selected rows; `deep` (pale blue) for strong emphasis.
- **Amber `you`:** only for "waiting for you", with `onYou` text.
- **Red `danger`:** only errors. No green or teal; the blue never drifts toward cyan.

## Surfaces

- Editorial, contemporary magazine: sans type at normal sizes, hierarchy from weight and spacing; no serif headlines, columns or rules.
- Soft continuous (squircle) corners from `Theme.Radius` (thumb 8, control 10, card 14, dialog 18), always `.continuous`, never pills.
- Borderless: fill, contrast and spacing separate surfaces. No shadows on board elements; elsewhere at most `Theme.Shadow`.
- Controls get a solid contrasting fill and a firm rounded shape; a toggle's fill is its state.
- Lines between board elements are faint and thin, with small end dots; selection is a solid accent ring.
- Post-its are written in the app's own hand font (BoardHand).

## Rules

- No gradients, no glass or material blurs.
- Ambient smoke/glow is allowed only when animated (slow drift and breathing).
- Text on any fill passes WCAG AA (`ThemeContrastTests` on both platforms).
- The app name never appears inside the UI.
- Copy explains options (one line per choice), never the product itself; it says "agent", not a provider name.

## Motion

Spring-based only (`.snappy`, `.smooth`, `.spring`, `.bouncy`).
