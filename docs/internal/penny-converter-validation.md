# Penny Goblin converter coverage

The Penny Goblin port exercises `ORIEL_NUI_EXPORT` with 34 computed-property
references: an application shell, payment row and seven dialogs, across
light/dark and desktop/phone variants. The app keeps a stable flex tree during
export because anonymous grid rows and fixed-position reparenting otherwise
change parentage between variants. Live JavaScript behavior is implemented by
the app's Zig controllers; export captures markup and computed styles.

The following exporter/compiler cases were covered while porting it:

- Nodes appearing only in a later variant get a base specification from their
  first appearance and start hidden in the default variant, even if their
  class already has a default rule.
- Box shadows split at commas outside parentheses, retaining `rgba(...)`.
- Theme-dependent monochrome SVG paint exports as `icon-color` plus
  `fill="currentColor"` / `stroke="currentColor"`. Geometry must remain equal
  across variants. Unsupported icon changes return an error. `icon-color`
  changes icon paint without changing the node's text color.
- Export allocation-failure tests cover partial construction and cleanup.

Use `zig build check-views -Dzig_ui=true -Dviews=<export-directory>` to compare
compiled properties with captured references. This proves property equality
with the native HTML renderer, not pixel equality with a browser. The CLI
formatter currently rejects stylesheet bodies accepted by the view compiler;
that remains a separate tooling gap.
