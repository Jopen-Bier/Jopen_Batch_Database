# UI style: tabs, switches and side menus

One look for every page (chosen 15-12-2026, "Folder tabs A"). The styles live
in `jopen-shared.css`; a page does not define its own. The Guard
(`tools/ci_guard.py`, check 4) fails on page-own tab CSS.

## Pick the level by what the switch does

| Level | Class | Use it when | Example |
|---|---|---|---|
| 1. Page tabs | `.jopen-tabs` | The page has several parts with their own content | Packaged goods: Products & EAN / SKU / Material |
| 2. Switch | `.jopen-seg` | One list, shown or filtered another way | Contracts: list / overview; Consumption forecast: malt / hops / … |
| 3. Side menu | `.jopen-side` | Many sections, grouped, on a wide page | Settings, Recipe analytics |

A page can combine them: side menu → page tabs → switch, never two of the
same level nested.

## Rules

- **Active** = dark hop green (`--jopen-hop-dark`) with white bold text, at
  every level. Red stays for the menu bar and for alerts.
- Mark the active item with `.active`, `aria-selected="true"` (role `tab`) or
  `aria-pressed="true"` (buttons in a group). The old Dutch `.actief` still
  works while a page is untranslated.
- On a phone the page tabs wrap to a next row as buttons, so every tab stays in
  view. The menu bar (`nav.js`) has its groups behind a **Menu** button on
  screens narrower than 1200 px.
- A count goes in `<span class="jopen-tab-count">(12)</span>` after the label.
- Keep the open tab in the URL hash (`packaging.html#products`) so a link or
  a reload opens the same tab.
- Hide a tab the role cannot see with `hidden`; do not grey it out.
- Group headings in a side menu: `<div class="jopen-side-group">`, a beige band
  (`--jopen-side-band`) darker than the hover colour, with dark green text.
- Only layout belongs in the page (margin, width, sticky position). Colours,
  borders and backgrounds come from `jopen-shared.css`.
- On a phone the tab row scrolls sideways; a side menu becomes a dropdown or
  wraps (page decides).

## Markup

```html
<nav class="jopen-tabs" role="tablist">
  <button type="button" role="tab" aria-selected="true">Products &amp; EAN <span class="jopen-tab-count">(267)</span></button>
  <button type="button" role="tab" aria-selected="false">SKU</button>
</nav>

<div class="jopen-seg" role="group" aria-label="View">
  <button type="button" aria-pressed="true">List</button>
  <button type="button" aria-pressed="false">Overview</button>
</div>

<nav class="jopen-side" aria-label="Sections">
  <div class="jopen-side-group">General</div>
  <button type="button" class="active">Breweries</button>
  <button type="button">Units</button>
</nav>
```

## Exception

The header tabs of the batch report (`.br-tabs` / `.br-tab` in
`batch-report.css`) keep their own look: they are part of the report sheet.
`.br-seg` there already matches level 2.
