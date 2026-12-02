'use strict';
'require baseclass';

/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * V2 Spatial Hardware Studio design-system manifest for luci-app-mtk-wed.
 *
 * The design tokens have a single source of truth: the static stylesheet
 * `mtk-wed.css`, where every `--mtkw-*` custom property is scoped under
 * `.mtkw-page` so nothing leaks into the host LuCI theme (Argon, Bootstrap,
 * Aurora, Material, Glass).
 *
 * - Light tokens (Spatial Alabaster Studio) are the `.mtkw-page` defaults.
 * - Dark tokens (Luminous Midnight-Slate) activate through
 *   `:root[data-mtkw-dark="1"] .mtkw-page` and `.mtkw-page.mtkw-dark`, which
 *   ui.js keeps in sync with the host theme at runtime.
 * - The stylesheet is loaded with `<link id="mtkw-ds-css" rel="stylesheet">`
 *   for strict CSP (`style-src 'self'` without `'unsafe-inline'`); tokens are
 *   never injected through `<style>` elements or inline `style` attributes,
 *   so this module ships no token copies that could drift from the CSS.
 */

return baseclass.extend({
	cssPath: 'view/mtk_wed/mtk-wed.css'
});
