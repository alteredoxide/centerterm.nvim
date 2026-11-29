# Fixing split handling on terminal resize

## The problem

With multiple splits open, resizing the terminal did not resize them:

```
[ v1 | v2 | v3 ]  --grow terminal width-->  [v1|v2|v3        ]
```

Everything squashed up against the left edge, leaving a large dead area on the
right. Two variants of the bug existed depending on the state:

1. **Not centered** (after `:Vs`): the plugin's resize handler bailed out
   early when auto-centering was off, so Neovim's native behavior applied.
   Neovim gives the entire width delta to the rightmost window, so growing
   the terminal fattened only the last split (and shrinking crushed it to 1
   column before touching the others).
2. **Centered** (padding windows active): growing the terminal gave the extra
   width entirely to the right padding window, which kept the plugin's
   content-width check satisfied ("still 120 columns!"), so no re-centering
   ever triggered. When the check *did* fire (content width had drifted),
   rebuilding the padding placed it around the main window only, stranding
   the left pad in the middle of the content group.

## Root causes

- Resize detection compared total content width against `center_width`, which
  is unchanged when the delta lands in a padding (or rightmost) window.
- The plugin only handled resizes when auto-centering was enabled, and there
  was no proportional distribution of a terminal resize across splits.
- Padding windows were created relative to the "main" window instead of the
  outermost content windows.
- Resizing a window in Neovim exchanges space with one adjacent window, so
  adjusting the padding alone skews the edge splits; content widths need to
  be redistributed afterwards.

## The fix

- Track the terminal width (`last_columns`) to detect real terminal resizes,
  and add a `VimResized` autocommand alongside `WinResized`.
- When centered: re-balance both padding windows to their target widths, then
  restore the content splits to a remembered width snapshot
  (`content_widths`), so split proportions survive terminal resizes exactly.
  If the content has drifted from `center_width` (e.g. via `equalalways`),
  the remembered proportions are scaled back into the centered area.
- When not centered: distribute the terminal resize proportionally across the
  splits, instead of letting Neovim dump it all on the rightmost window.
- Create padding around the outermost content windows (found via
  `getwininfo().wincol`), keeping padding on the outside as documented.
- Guard against nil/invalid window ids, and ignore floating windows when
  counting content windows.

## Verification

11 headless scenarios cover grow/shrink, single window and splits,
`equalalways` drift, too-narrow un-centering and recovery, a mangled layout
self-healing, the `:Vx` flow (previously spammed `Invalid 'win'` errors), and
manual resize interactions. Repeated grow/shrink stress tests show no
proportion drift.
