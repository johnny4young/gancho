#!/usr/bin/env node
// Generate site/rss.xml (RSS 2.0) from Keep a Changelog entries in CHANGELOG.md.
// Only versions with a git tag v<version> are published, since each item links
// to its release page. --tags v1,v2 overrides `git tag --list`; --include-untagged
// skips the filter (structure checks on shallow clones).
import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const SITE_URL = 'https://gancho.app/';
const FEED_URL = 'https://gancho.app/rss.xml';
const RELEASE_TAG_BASE = 'https://github.com/johnny4young/gancho/releases/tag/v';

function parseArgs(argv) {
  let input = resolve(REPO_ROOT, 'CHANGELOG.md');
  let output = resolve(REPO_ROOT, 'site/rss.xml');
  let tags = null;
  let includeUntagged = false;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--input' && argv[i + 1]) {
      input = resolve(argv[++i]);
    } else if (arg === '--output' && argv[i + 1]) {
      output = resolve(argv[++i]);
    } else if (arg === '--tags' && argv[i + 1]) {
      tags = new Set(argv[++i].split(',').filter(Boolean));
    } else if (arg === '--include-untagged') {
      includeUntagged = true;
    } else {
      throw new Error(`Unknown or incomplete argument: ${arg}`);
    }
  }
  return { input, output, tags, includeUntagged };
}

function stripInvalidXmlChars(text) {
  // XML 1.0 forbids C0 control characters except TAB, LF, and CR.
  return text.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF]/g, '');
}

function escapeXml(text) {
  return stripInvalidXmlChars(String(text))
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
}

function toRfc822Date(isoDate) {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(isoDate);
  if (!match) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const dt = new Date(Date.UTC(year, month - 1, day, 0, 0, 0));
  if (
    dt.getUTCFullYear() !== year ||
    dt.getUTCMonth() !== month - 1 ||
    dt.getUTCDate() !== day
  ) {
    return null;
  }
  return dt.toUTCString();
}

function formatInlineMarkdown(raw) {
  const tokens = [];
  const stash = (html) => {
    const id = `\uE000${tokens.length}\uE001`;
    tokens.push(html);
    return id;
  };

  let text = escapeXml(raw);

  // Preserve inline code first so markdown syntax inside backticks stays literal.
  text = text.replace(/`([^`]+)`/g, (_, code) => stash(`<code>${code}</code>`));
  // One level of balanced parentheses is allowed inside a URL.
  text = text.replace(
    /\[([^\]]+)\]\((https:\/\/(?:[^()\s]|\([^()\s]*\))+)\)/g,
    (_, label, url) => stash(`<a href="${url}">${label.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')}</a>`),
  );
  text = text.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');

  // Stashed link labels can hold stashed code tokens, so restore until none remain.
  const restore = /\uE000(\d+)\uE001/g;
  while (restore.test(text)) text = text.replace(restore, (_, idx) => tokens[Number(idx)]);
  return text;
}

function renderSectionHtml(lines) {
  const blocks = [];
  let listItems = [];
  let paragraph = [];

  const flushList = () => {
    if (!listItems.length) return;
    blocks.push(
      `<ul>${listItems.map((item) => `<li>${formatInlineMarkdown(item)}</li>`).join('')}</ul>`,
    );
    listItems = [];
  };

  const flushParagraph = () => {
    if (!paragraph.length) return;
    blocks.push(`<p>${formatInlineMarkdown(paragraph.join(' '))}</p>`);
    paragraph = [];
  };

  for (const rawLine of lines) {
    const line = rawLine.trimEnd();
    const trimmed = line.trim();

    if (!trimmed) {
      flushParagraph();
      continue;
    }
    // Skip Markdown reference link definitions at the bottom of a changelog.
    if (/^\[[^\]]+\]:\s+https?:\/\//.test(trimmed)) {
      continue;
    }

    const heading = /^###\s+(.+)$/.exec(trimmed);
    if (heading) {
      flushParagraph();
      flushList();
      blocks.push(`<h3>${formatInlineMarkdown(heading[1].trim())}</h3>`);
      continue;
    }

    const bullet = /^[-*]\s+(.+)$/.exec(trimmed);
    if (bullet) {
      flushParagraph();
      listItems.push(bullet[1].trim());
      continue;
    }

    if (listItems.length && /^\s+/.test(line)) {
      listItems[listItems.length - 1] += ` ${trimmed}`;
      continue;
    }

    flushList();
    paragraph.push(trimmed);
  }

  flushParagraph();
  flushList();
  return blocks.join('\n');
}

function parseChangelog(markdown) {
  const lines = markdown.split(/\r?\n/);
  const releases = [];
  let current = null;

  for (const line of lines) {
    const header = /^##\s+\[([^\]]+)\]\s*(.*)$/.exec(line.trim());
    if (header) {
      if (current) releases.push(current);
      const rawVersion = header[1].trim();
      const dateStr = /\d{4}-\d{2}-\d{2}/.exec(header[2])?.[0] || '';
      if (rawVersion.toLowerCase() === 'unreleased') {
        current = null;
        continue;
      }
      if (!dateStr) {
        throw new Error(`Release heading without a date: ${line.trim()}`);
      }
      const pubDate = toRfc822Date(dateStr);
      if (!pubDate) {
        throw new Error(`Invalid release date "${dateStr}" for version ${rawVersion}`);
      }
      current = {
        version: rawVersion.replace(/^v/i, ''),
        date: dateStr,
        pubDate,
        lines: [],
      };
      continue;
    }
    if (current) current.lines.push(line);
  }
  if (current) releases.push(current);
  return releases;
}

function buildRssXml(releases) {
  const lastBuildDate = releases[0].pubDate;
  const itemsXml = releases
    .map((release) => {
      const link = `${RELEASE_TAG_BASE}${encodeURIComponent(release.version)}`;
      const descriptionHtml =
        renderSectionHtml(release.lines) || `<p>Release v${escapeXml(release.version)}.</p>`;
      return [
        '    <item>',
        `      <title>Gancho v${escapeXml(release.version)}</title>`,
        `      <link>${escapeXml(link)}</link>`,
        `      <guid isPermaLink="true">${escapeXml(link)}</guid>`,
        `      <pubDate>${escapeXml(release.pubDate)}</pubDate>`,
        `      <description>${escapeXml(descriptionHtml)}</description>`,
        '    </item>',
      ].join('\n');
    })
    .join('\n');

  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">',
    '  <channel>',
    '    <title>Gancho Releases</title>',
    `    <link>${escapeXml(SITE_URL)}</link>`,
    '    <description>Release notes for Gancho — a private-by-design clipboard history and snippet library for Mac, iPhone, and iPad.</description>',
    '    <language>en</language>',
    `    <lastBuildDate>${escapeXml(lastBuildDate)}</lastBuildDate>`,
    `    <atom:link href="${escapeXml(FEED_URL)}" rel="self" type="application/rss+xml"/>`,
    itemsXml,
    '  </channel>',
    '</rss>',
    '',
  ].join('\n');
}

function main() {
  const { input, output, tags, includeUntagged } = parseArgs(process.argv.slice(2));
  const markdown = readFileSync(input, 'utf8');
  const tagged =
    tags ??
    new Set(
      execFileSync('git', ['tag', '--list', 'v*'], { cwd: REPO_ROOT, encoding: 'utf8' })
        .split('\n')
        .filter(Boolean),
    );
  const releases = parseChangelog(markdown).filter(
    (release) => includeUntagged || tagged.has(`v${release.version}`),
  );

  if (releases.length === 0) {
    console.error(`generate-rss: no dated, tagged release entries found in ${input}`);
    process.exit(1);
  }

  const xml = buildRssXml(releases);
  mkdirSync(dirname(output), { recursive: true });
  writeFileSync(output, xml, 'utf8');
  console.log(`✓ Generated ${output} (${releases.length} releases)`);
}

main();
