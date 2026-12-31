// Neutral small-text pairs from source colors, alpha composited in sRGB, not full WCAG:
// https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
const CSS = read('site/styles.css');
const HTML = read('site/index.html');
const PRIVACY_HTML = read('site/privacy/index.html');

function block(source, pattern, name) {
  const match = source.match(pattern);
  assert.ok(match, `Missing ${name}`);
  return match[1];
}

function tokens(body) {
  return Object.fromEntries([...body.matchAll(/(--[\w-]+)\s*:\s*([^;]+);/g)].map((m) => [m[1], m[2]]));
}

function themeTokens() {
  const base = tokens(block(CSS, /:root\s*\{([^{}]+)\}/, ':root tokens'));
  const marker = '@media (prefers-color-scheme: dark)';
  assert.ok(CSS.includes(marker), 'Missing automatic dark theme');
  const automatic = CSS.slice(CSS.indexOf(marker) + marker.length);
  const themes = {
    'automatic-light': base,
    'automatic-dark': { ...base, ...tokens(block(automatic, /:root\s*\{([^{}]+)\}/, 'dark tokens')) },
  };
  for (const theme of ['light', 'dark']) {
    const pattern = new RegExp(`:root\\[data-theme="${theme}"\\]\\s*\\{([^{}]+)\\}`);
    themes[`explicit-${theme}`] = { ...base, ...tokens(block(CSS, pattern, `${theme} theme`)) };
  }
  return themes;
}

function panelThemes() {
  const base = tokens(block(CSS, /:root\s*\{([^{}]+)\}/, ':root tokens'));
  const result = {};
  for (const theme of ['light', 'dark']) {
    const pattern = new RegExp(`\\.panel\\[data-panel-theme="${theme}"\\]\\s*\\{([^{}]+)\\}`);
    result[theme] = { ...base, ...tokens(block(CSS, pattern, `.panel ${theme} tokens`)) };
  }
  return result;
}

function color(value, palette) {
  value = value.trim();
  if (value.startsWith('var(')) {
    const name = value.slice(4, -1);
    assert.ok(name in palette, `Unknown token ${name}`);
    return color(palette[name], palette);
  }
  if (value.startsWith('#')) {
    assert.match(value, /^#[\da-f]{6}$/i, `Unsupported hex color: ${value}`);
    return [1, 3, 5].map((i) => Number.parseInt(value.slice(i, i + 2), 16) / 255).concat(1);
  }
  const match = value.match(/^rgba\(([^)]+)\)$/);
  assert.ok(match, `Unsupported color: ${value}`);
  const components = match[1].split(',').map(Number);
  assert.ok(components.length === 4 && components.every(Number.isFinite), `Invalid rgba color: ${value}`);
  return [...components.slice(0, 3).map((c) => c / 255), components[3]];
}

function over(foreground, background) {
  const alpha = foreground[3];
  return foreground.slice(0, 3).map((c, i) => c * alpha + background[i] * (1 - alpha)).concat(1);
}

function luminance(rgb) {
  const linear = rgb.slice(0, 3).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4));
  return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722;
}

function contrast(foreground, background) {
  const values = [luminance(over(foreground, background)), luminance(background)];
  return (Math.max(...values) + 0.05) / (Math.min(...values) + 0.05);
}

function style(selector, source = HTML) {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return block(source, new RegExp(`^\\s*${escaped}\\s*\\{([^{}]+)\\}`, 'm'), `style for ${selector}`);
}

// Share of --accent mixed into a pill's own background, e.g. 10 for a 10% tint.
function accentTint(body) {
  const match = body.match(/background:\s*color-mix\(in srgb,\s*var\(--accent\)\s+(\d+)%,\s*transparent\)/);
  return match ? Number(match[1]) / 100 : null;
}

// Bounded source pairs: no brand/syntax colors, gradients or blur.
const PAIRS = [
  ['.price-fine', '--text-tertiary', '--surface-card', false],
  ['.price-tier', '--text-tertiary', '--surface-card', false],
  ['.price-was', '--text-tertiary', '--surface-card', false],
  ['.price-note', '--text-secondary', '--surface-card', false],
  ['.price-badge', '--green-600', '--surface-card', false, true],
  ['.bundle-title', '--text-primary', '--surface-card', false],
  ['.bundle-summary', '--text-secondary', '--surface-card', false],
  ['.bundle-meta', '--text-tertiary', '--surface-card', false],
  ['.bundle-now', '--text-primary', '--surface-card', false],
  ['.bundle-was', '--text-tertiary', '--surface-card', false],
  ['.foot-note', '--text-tertiary', '--surface-app', false],
  ['.hero-foot', '--text-tertiary', '--surface-app', false],
  ['.sa-note', '--text-tertiary', '--surface-app', false],
  ['.ph-search', '--text-tertiary', '--surface-app', true],
  ['.ic-card .tier', '--text-tertiary', '--surface-card', true],
  ['.updates-label', '--text-secondary', '--surface-card', false],
  ['.updates-check-label', '--text-secondary', '--surface-card', false],
  ['.updates-status', '--text-secondary', '--surface-card', false],
  ['.updates-status[data-tone="ok"]', '--accent-text', '--surface-card', false],
  ['.updates-status[data-tone="err"]', '--danger', '--surface-card', false],
  ['.updates-fine', '--text-secondary', '--surface-card', false],
  ['.updates-rss', '--accent-text', '--surface-card', false],
  ['.updates-input::placeholder', '--text-tertiary', '--surface-app', false],
];

test('formula matches known values', () => {
  const black = [0, 0, 0, 1], white = [1, 1, 1, 1];
  assert.equal(contrast(black, white), 21);
  assert.equal(contrast(white, black), 21);
  assert.equal(contrast(black, black), 1);
  assert.ok(Math.abs(contrast([0, 0, 0, 0.5], white) - 3.976653) < 0.0000005);
});

test('pairs still describe the actual small-text styles', () => {
  for (const [selector, foreground, , selected, tinted] of PAIRS) {
    const body = style(selector);
    assert.ok(body.includes(`color: var(${foreground})`), selector);
    if (tinted) assert.ok(accentTint(body), `${selector} accent tint`);
    if (selected) assert.ok(body.includes('background: var(--surface-selection)'), selector);
  }
  for (const [selector, background] of [['.price-card', '--surface-card'], ['.bundle-card', '--surface-card'], ['.ic-card', '--surface-card'],
    ['.updates-card', '--surface-card'], ['.phone-scr', '--surface-app'], ['body', '--surface-app']]) {
    assert.ok(style(selector).includes(`background: var(${background})`), selector);
  }
});

test('primary, secondary and tertiary hierarchy is preserved', () => {
  for (const [theme, palette] of Object.entries(themeTokens())) {
    for (const surface of ['--surface-app', '--surface-card']) {
      const background = color(palette[surface], palette);
      const [primary, secondary, tertiary] = ['--text-primary', '--text-secondary', '--text-tertiary']
        .map((token) => contrast(color(palette[token], palette), background));
      assert.ok(primary > secondary && secondary > tertiary, `${theme} ${surface}`);
    }
  }
});

test('small-text pairs meet 4.5:1 without rounding', () => {
  for (const [theme, palette] of Object.entries(themeTokens())) {
    for (const [selector, foreground, background, selected, tinted] of PAIRS) {
      let surface = color(palette[background], palette);
      if (selected) surface = over(color(palette['--surface-selection'], palette), surface);
      if (tinted) surface = over([...color(palette['--accent'], palette).slice(0, 3), accentTint(style(selector))], surface);
      const ratio = contrast(color(palette[foreground], palette), surface);
      assert.ok(ratio >= 4.5, `${theme} ${selector}: ${ratio.toFixed(6)}:1`);
    }
  }
});

test('showcase panel styles and switcher controls meet 4.5:1 across all appearance states', () => {
  const panelRule = style('.panel');
  assert.ok(panelRule.includes('var(--panel-glass-bg)'), '.panel uses --panel-glass-bg');
  assert.ok(panelRule.includes('color: var(--text-primary)'), '.panel sets color: var(--text-primary)');
  const solidRule = style('.panel[data-panel-surface="solid"]');
  assert.ok(solidRule.includes('var(--panel-solid-bg)'), 'solid panel uses --panel-solid-bg');
  for (const [selector, foreground, background] of [
    ['.clip .p', '--text-tertiary', null],
    ['.clip:not(.sel):hover', null, '--panel-control'],
    ['.keycap', '--text-secondary', '--panel-control'],
    ['.keycap.ret', '--panel-on-lime', '--panel-lime'],
  ]) {
    const rule = style(selector);
    if (foreground) assert.ok(rule.includes(`color: var(${foreground})`), selector);
    if (background) assert.ok(rule.includes(`background: var(${background})`), selector);
  }

  for (const [theme, palette] of Object.entries(themeTokens())) {
    const appBg = color(palette['--surface-app'], palette);
    const segBg = over(color(palette['--surface-selection'], palette), appBg);
    const inactiveRatio = contrast(color(palette['--text-secondary'], palette), segBg);
    assert.ok(inactiveRatio >= 4.5, `${theme} .seg button: ${inactiveRatio.toFixed(6)}:1`);
    const activeBg = color(palette['--surface-card'], palette);
    const activeRatio = contrast(color(palette['--text-primary'], palette), activeBg);
    assert.ok(activeRatio >= 4.5, `${theme} .seg button[aria-pressed=true]: ${activeRatio.toFixed(6)}:1`);
  }

  const backdrops = {
    lightPage: color('#f5f5f7', {}),
    darkPage: color('#1c1c1e', {}),
    white: color('#ffffff', {}),
    greenOrb: color('#34c759', {}),
    blueOrb: color('#0277b5', {}),
  };

  for (const [panelTheme, palette] of Object.entries(panelThemes())) {
    const selection = color(palette['--surface-selection'], palette);
    const control = color(palette['--panel-control'], palette);
    const returnRatio = contrast(color(palette['--panel-on-lime'], palette), color(palette['--panel-lime'], palette));
    assert.ok(returnRatio >= 4.5, `${panelTheme} Return keycap: ${returnRatio.toFixed(6)}:1`);
    const sheen = color(palette['--panel-glass-sheen'], palette);
    const textTokens = ['--text-primary', '--text-secondary', '--text-tertiary', '--accent-text'];
    const surfaceKinds = [
      ['solid', '--panel-solid-bg', false],
      ['glass', '--panel-glass-bg', false],
      ['glass-sheen', '--panel-glass-bg', true],
      ['glass-fallback', '--panel-glass-fallback', false],
    ];
    for (const [surfaceKind, bgToken, applySheen] of surfaceKinds) {
      const panelColor = color(palette[bgToken], palette);
      for (const [bgName, pageBg] of Object.entries(backdrops)) {
        let base = over(panelColor, pageBg);
        if (applySheen) base = over(sheen, base);
        const selected = over(selection, base);
        const [primary, secondary, tertiary] = ['--text-primary', '--text-secondary', '--text-tertiary']
          .map((t) => contrast(color(palette[t], palette), base));
        assert.ok(primary > secondary && secondary > tertiary, `${panelTheme}-${surfaceKind} over ${bgName} hierarchy`);
        for (const token of textTokens) {
          const fg = color(palette[token], palette);
          const baseRatio = contrast(fg, base);
          const selRatio = contrast(fg, selected);
          assert.ok(baseRatio >= 4.5, `${panelTheme}-${surfaceKind} over ${bgName} ${token}: ${baseRatio.toFixed(6)}:1`);
          assert.ok(selRatio >= 4.5, `${panelTheme}-${surfaceKind} selected over ${bgName} ${token}: ${selRatio.toFixed(6)}:1`);
        }
        const hovered = over(control, base);
        const rowRatio = contrast(color(palette['--text-tertiary'], palette), hovered);
        assert.ok(rowRatio >= 4.5, `${panelTheme}-${surfaceKind} hovered row over ${bgName}: ${rowRatio.toFixed(6)}:1`);
        const keycapRatio = contrast(color(palette['--text-secondary'], palette), over(control, hovered));
        assert.ok(keycapRatio >= 4.5, `${panelTheme}-${surfaceKind} keycap over ${bgName}: ${keycapRatio.toFixed(6)}:1`);
      }
    }
  }
});

test('download CTA accent and DMG size badge meet 4.5:1 across themes', () => {
  const accentBody = style('.btn-accent');
  assert.ok(accentBody.includes('background: var(--accent)'));
  assert.ok(accentBody.includes('color: var(--text-on-accent)'));

  const hoverBody = style('.btn-accent:hover');
  assert.ok(hoverBody.includes('background: var(--green-hover)'));

  const metaBody = style('.btn-meta');
  assert.ok(metaBody.includes('color: var(--text-on-accent)'));
  const bgMatch = metaBody.match(/background:\s*(rgba\([^)]+\))/);
  assert.ok(bgMatch, '.btn-meta rgba background');

  for (const [theme, palette] of Object.entries(themeTokens())) {
    const ink = color(palette['--text-on-accent'], palette);
    for (const [state, bgToken] of [['base', '--accent'], ['hover', '--green-hover']]) {
      const surface = color(palette[bgToken], palette);
      const btnRatio = contrast(ink, surface);
      assert.ok(btnRatio >= 4.5, `${theme} .btn-accent (${state}): ${btnRatio.toFixed(6)}:1`);

      const metaSurface = over(color(bgMatch[1], palette), surface);
      const metaRatio = contrast(ink, metaSurface);
      assert.ok(metaRatio >= 4.5, `${theme} .btn-meta (${state}): ${metaRatio.toFixed(6)}:1`);
    }
  }
});

test('hero panel theme is resolved before first paint', () => {
  const boot = HTML.match(/<script data-panel-boot>([\s\S]*?)<\/script>/);
  assert.ok(boot, 'Missing panel boot script');
  for (const [stored, osDark, expected] of [[null, false, 'light'], [null, true, 'dark'], ['light', true, 'light'], ['dark', false, 'dark']]) {
    const attrs = {};
    const pressed = [];
    const buttons = ['dark', 'light'].map((v) => ({ dataset: { panelThemeVal: v }, setAttribute: (_, x) => pressed.push([v, x]) }));
    vm.runInNewContext(boot[1], {
      localStorage: { getItem: () => stored },
      matchMedia: () => ({ matches: osDark }),
      document: {
        getElementById: () => ({ setAttribute: (k, v) => { attrs[k] = v; } }),
        querySelectorAll: () => buttons,
      },
    });
    assert.equal(attrs['data-panel-theme'], expected, `stored=${stored} osDark=${osDark}`);
    assert.deepEqual(pressed.find(([, x]) => x === 'true')?.[0], expected);
  }
});

test('privacy page small-text pairs meet 4.5:1 across all themes', () => {
  const privacyPairs = [
    ['.policy-meta', '--text-tertiary', '--surface-app', false],
    ['.policy-meta strong', '--text-primary', '--surface-app', false],
    ['.policy-kicker', '--accent-text', '--surface-app', false],
    ['.summary-card p', '--text-secondary', '--surface-card', false],
    ['.summary-label', '--text-tertiary', '--surface-card', false],
    ['.toc-link', '--text-secondary', '--surface-card', false],
    ['.policy-section p', '--text-secondary', '--surface-card', false],
    ['.policy-section li', '--text-secondary', '--surface-card', false],
    ['.policy-note', '--text-secondary', '--surface-card', true],
    ['.policy-table th', '--text-tertiary', '--surface-card', true],
    ['.policy-table td', '--text-secondary', '--surface-card', false],
    ['.policy-table .field-name', '--text-primary', '--surface-card', false],
    ['.badge-enc', '--accent-text', '--surface-card', false],
    ['.badge-plain', '--text-secondary', '--surface-card', true],
    ['.inline-link', '--accent-text', '--surface-card', false],
    ['.foot-note', '--text-tertiary', '--surface-app', false],
    ['.foot-links a', '--text-secondary', '--surface-app', false],
    ['.nav-links a', '--text-secondary', '--surface-card', false],
  ];

  for (const [selector, foreground, , selected] of privacyPairs) {
    const body = style(selector, PRIVACY_HTML);
    assert.ok(body.includes(`color: var(${foreground})`), `privacy ${selector} color`);
    if (selected) assert.ok(body.includes('background: var(--surface-selection)'), `privacy ${selector} selection bg`);
  }

  for (const [selector, background] of [
    ['body', '--surface-app'],
    ['.summary-card', '--surface-card'],
    ['.policy-section', '--surface-card'],
    ['.toc-link', '--surface-card'],
  ]) {
    assert.ok(style(selector, PRIVACY_HTML).includes(`background: var(${background})`), `privacy ${selector} bg`);
  }

  for (const [theme, palette] of Object.entries(themeTokens())) {
    const appBg = color(palette['--surface-app'], palette);
    const segBg = over(color(palette['--surface-selection'], palette), appBg);
    const inactiveRatio = contrast(color(palette['--text-secondary'], palette), segBg);
    assert.ok(inactiveRatio >= 4.5, `privacy ${theme} .seg button: ${inactiveRatio.toFixed(6)}:1`);
    const activeBg = color(palette['--surface-card'], palette);
    const activeRatio = contrast(color(palette['--text-primary'], palette), activeBg);
    assert.ok(activeRatio >= 4.5, `privacy ${theme} .seg button[aria-pressed=true]: ${activeRatio.toFixed(6)}:1`);

    for (const [selector, foreground, background, selected] of privacyPairs) {
      let surface = color(palette[background], palette);
      if (selected) surface = over(color(palette['--surface-selection'], palette), surface);
      const ratio = contrast(color(palette[foreground], palette), surface);
      assert.ok(ratio >= 4.5, `privacy ${theme} ${selector}: ${ratio.toFixed(6)}:1`);
    }
  }
});
