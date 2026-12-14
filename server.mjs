#!/usr/bin/env node
/**
 * photo-directory —— 把本地目录（例如 /home/photos）做成和 r2-directory 一样的目录浏览页。
 *
 * 零依赖，只用 Node.js 内置模块，Node >= 18。
 *
 * 环境变量：
 *   ROOT_DIR         照片根目录，默认 /home/photos
 *   PORT             监听端口，默认 8787
 *   HOST             监听地址，默认 127.0.0.1（交给 Caddy 反代，不要直接暴露公网）
 *   BASE_PATH        挂载在子路径时填，例如 /photos；域名根目录留空
 *   SITE_TITLE       页面标题，默认 Photos
 *   FILE_CACHE_CONTROL  文件缓存策略，默认 public, max-age=604800
 *   LIST_CACHE_CONTROL  目录页缓存策略，默认 public, max-age=30
 *   ENABLE_JSON      false 关闭 ?json=1 与 /__api/list
 *   HIDE_DOTFILES    true 时隐藏 . 开头的文件和目录，默认 true
 *   FOLLOW_SYMLINKS  false 时不跟随目录内软链接，默认 true（跟随后仍会校验是否越出 ROOT_DIR）
 */

import http from 'node:http';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { renderListing, renderErrorPage } from './render.mjs';
import { mimeType } from './mime.mjs';

const ROOT = path.resolve(process.env.ROOT_DIR || '/home/photos');
const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const BASE = normalizeBase(process.env.BASE_PATH || '');
const SITE_TITLE = (process.env.SITE_TITLE || 'Photos').trim();
const AUTHOR = (process.env.AUTHOR || 'xiviewer').trim();
const AUTHOR_URL = (process.env.AUTHOR_URL || `https://github.com/${AUTHOR}`).trim();
const FILE_CACHE = process.env.FILE_CACHE_CONTROL || 'public, max-age=604800';
const LIST_CACHE = process.env.LIST_CACHE_CONTROL || 'public, max-age=30';
const ENABLE_JSON = (process.env.ENABLE_JSON ?? 'true').toLowerCase() !== 'false';
const HIDE_DOTFILES = (process.env.HIDE_DOTFILES ?? 'true').toLowerCase() !== 'false';
const FOLLOW_SYMLINKS = (process.env.FOLLOW_SYMLINKS ?? 'true').toLowerCase() !== 'false';
const PER_PAGE = 500;
const REAL_ROOT = fs.realpathSync(ROOT);

const FAVICON = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20" width="32" height="32"><rect width="20" height="20" rx="4" fill="#ff5627"/><path d="M4 7.2c0-.8.6-1.4 1.4-1.4h2.6l1.4 1.7h5.2c.8 0 1.4.6 1.4 1.4v4.9c0 .8-.6 1.4-1.4 1.4H5.4C4.6 15.2 4 14.6 4 13.8V7.2Z" fill="#fff"/></svg>`;

/* ------------------------------------------------------------------ 入口 ---- */

const server = http.createServer((req, res) => {
  handle(req, res).catch((err) => {
    console.error('[photo-directory]', req.method, req.url, err);
    if (!res.headersSent) {
      send(res, 500, renderErrorPage(500, '服务器错误', '读取文件时出错，请稍后重试。', SITE_TITLE, BASE), {
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      });
    } else {
      res.destroy();
    }
  });
});

server.listen(PORT, HOST, () => {
  console.log(`photo-directory listening on http://${HOST}:${PORT}${BASE}/  (root: ${ROOT})`);
});

/* ------------------------------------------------------------------ 路由 ---- */

async function handle(req, res) {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);

  if (req.method === 'OPTIONS') {
    res.writeHead(204, cors('GET, HEAD, OPTIONS'));
    return res.end();
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, { allow: 'GET, HEAD, OPTIONS', ...cors('GET, HEAD, OPTIONS') });
    return res.end('Method Not Allowed');
  }

  // 子路径挂载：/photos 或 /photos/ 统一跳到 /photos/
  let rel = url.pathname;
  if (BASE) {
    if (rel === BASE) {
      return redirect(res, `${BASE}/${url.search}`);
    }
    if (!rel.startsWith(BASE + '/')) {
      return send404(res, '找不到页面', `这个地址不在 ${BASE}/ 下。`);
    }
    rel = rel.slice(BASE.length);
  }

  const norm = normalizePath(rel);
  if (!norm) {
    return send(res, 400, renderErrorPage(400, '路径不合法', '路径中包含无法解析或非法的片段。', SITE_TITLE, BASE), {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
    });
  }

  if (norm.path === '/favicon.svg' || norm.path === '/favicon.ico') {
    res.writeHead(200, { 'content-type': 'image/svg+xml', 'cache-control': 'public, max-age=604800' });
    return res.end(req.method === 'HEAD' ? undefined : FAVICON);
  }

  if (norm.path === '/__api/list') {
    if (!ENABLE_JSON) return sendJson(res, 404, { error: 'JSON API disabled' });
    return handleApi(req, res, url);
  }

  const segments = norm.path === '/' ? [] : norm.path.slice(1).split('/');
  if (HIDE_DOTFILES && segments.some((s) => s.startsWith('.'))) {
    return send404(res, '找不到这个文件', '这个路径不可访问。');
  }
  const abs = resolveSafe(segments);
  if (!abs) {
    return send(res, 400, renderErrorPage(400, '路径不合法', '路径越出了根目录。', SITE_TITLE, BASE), {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
    });
  }

  const st = await statSafe(abs);

  if (!norm.trailingSlash) {
    if (st && st.isFile()) return serveFile(req, res, url, abs, st, segments, norm.path);
    if (st && st.isDirectory()) return redirect(res, `${BASE}${encodePath(norm.path)}/${url.search}`);
    return send404(res, '找不到这个文件', `根目录里没有 ${norm.path} 这个文件。`);
  }

  if (!st) return send404(res, '找不到这个目录', `根目录里没有 ${norm.path} 这个目录。`);
  if (!st.isDirectory()) return redirect(res, `${BASE}${encodePath(norm.path.replace(/\/$/, ''))}${url.search}`);
  const publicPath = norm.path === '/' ? '/' : `${norm.path}/`;
  return serveListing(req, res, url, abs, publicPath, segments);
}

/* ------------------------------------------------------------------ 目录 ---- */

async function serveListing(req, res, url, abs, publicPath, segments) {
  const sortParam = url.searchParams.get('sort');
  const sort = sortParam === 'size' || sortParam === 'date' ? sortParam : 'name';
  const order = url.searchParams.get('order') === 'desc' ? 'desc' : 'asc';
  const page = Math.max(1, Number(url.searchParams.get('page')) || 1);

  let entries = await listDir(abs, segments);
  entries = sortEntries(entries, sort, order);

  const total = entries.length;
  const pages = Math.max(1, Math.ceil(total / PER_PAGE));
  const pageEntries = entries.slice((page - 1) * PER_PAGE, page * PER_PAGE);

  const jsonHref = ENABLE_JSON ? withQuery(publicPath, url, { json: '1', sort, order, page: null }) : null;

  if (wantsJson(url, req)) {
    if (!ENABLE_JSON) return sendJson(res, 404, { error: 'JSON API disabled' });
    return sendJson(
      res,
      200,
      {
        path: `${BASE}${publicPath}`,
        prefix: publicPath === '/' ? '' : publicPath.slice(1),
        sort,
        order,
        count: pageEntries.length,
        total,
        page,
        pages,
        truncated: pages > 1,
        next: page < pages ? withQuery(publicPath, url, { page: String(page + 1) }) : null,
        entries: pageEntries.map((e) => withUrl(e)),
      },
      { 'cache-control': LIST_CACHE, vary: 'Accept' },
    );
  }

  const crumbs = segments.map((name, i) => ({
    name,
    href: `${BASE}/${segments.slice(0, i + 1).map(encodeSegment).join('/')}/`,
  }));

  const parentHref =
    publicPath === '/' ? null : `${BASE}${encodePath(publicPath.replace(/[^/]+\/$/, '')) || '/'}`;

  const view = {
    siteTitle: SITE_TITLE,
    author: AUTHOR,
    authorUrl: AUTHOR_URL,
    path: publicPath,
    basePath: BASE,
    crumbs,
    entries: pageEntries.map((e) => ({
      name: e.name,
      href: hrefFor(e),
      type: e.type,
      size: e.type === 'directory' ? '—' : formatSize(e.size ?? 0),
      date: e.lastModified ? formatDate(e.lastModified) : '—',
      title: e.type === 'file' ? `${e.path} · ${formatSize(e.size ?? 0)}` : `${e.path}/`,
    })),
    total,
    page,
    pages,
    truncated: pages > 1,
    nextHref: page < pages ? withQuery(publicPath, url, { page: String(page + 1) }) : null,
    prevHref: page > 1 ? withQuery(publicPath, url, { page: String(page - 1) }) : null,
    jsonHref,
    sort,
    order,
    sortHrefs: {
      name: withQuery(publicPath, url, { sort: 'name', order: nextOrder(sort, order, 'name'), page: null }),
      size: withQuery(publicPath, url, { sort: 'size', order: nextOrder(sort, order, 'size'), page: null }),
      date: withQuery(publicPath, url, { sort: 'date', order: nextOrder(sort, order, 'date'), page: null }),
    },
    parentHref,
  };

  const headers = {
    'content-type': 'text/html; charset=utf-8',
    'cache-control': LIST_CACHE,
    vary: 'Accept',
    'x-content-type-options': 'nosniff',
  };
  if (req.method === 'HEAD') {
    res.writeHead(200, headers);
    return res.end();
  }
  res.writeHead(200, headers);
  res.end(renderListing(view));
}

async function listDir(abs, segments) {
  const dirents = await fsp.readdir(abs, { withFileTypes: true });
  const basePublic = '/' + segments.map(encodeSegment).join('/');
  const prefix = basePublic === '/' ? '' : basePublic;

  const out = [];
  await Promise.all(
    dirents.map(async (d) => {
      if (HIDE_DOTFILES && d.name.startsWith('.')) return;
      if (d.isSymbolicLink() && !FOLLOW_SYMLINKS) return;

      const full = path.join(abs, d.name);
      const st = await statSafe(full);
      if (!st) return;

      // 软链接 / 绑定挂载可能指到根目录之外，一律不展示，避免越权读取
      if (!(await insideRoot(full))) return;

      const isDir = st.isDirectory();
      out.push({
        name: d.name,
        path: `${prefix}/${d.name}${isDir ? '/' : ''}`,
        type: isDir ? 'directory' : 'file',
        size: isDir ? undefined : st.size,
        lastModified: st.mtime.toISOString(),
      });
    }),
  );
  return out;
}

function sortEntries(entries, sort, order) {
  const collator = new Intl.Collator('zh-Hans-CN', { numeric: true, sensitivity: 'base' });
  const dir = order === 'desc' ? -1 : 1;
  return entries.sort((a, b) => {
    if (a.type !== b.type) return a.type === 'directory' ? -1 : 1;
    let cmp = 0;
    if (sort === 'size') cmp = (a.size ?? 0) - (b.size ?? 0);
    else if (sort === 'date') cmp = (a.lastModified ?? '').localeCompare(b.lastModified ?? '');
    else cmp = collator.compare(a.name, b.name);
    if (cmp === 0) cmp = collator.compare(a.name, b.name);
    return cmp * dir;
  });
}

/* ------------------------------------------------------------------ 文件 ---- */

async function serveFile(req, res, url, abs, st, segments, publicPath) {
  if (!(await insideRoot(abs))) return send404(res, '找不到这个文件', '这个文件不在根目录内。');

  const etag = `"${st.size.toString(16)}-${Math.floor(st.mtimeMs).toString(16)}"`;
  const lastModified = st.mtime.toUTCString();

  if (isNotModified(req, etag, st.mtimeMs)) {
    res.writeHead(304, { etag, 'cache-control': FILE_CACHE, 'last-modified': lastModified });
    return res.end();
  }

  const fileName = segments[segments.length - 1];
  const headers = {
    'content-type': mimeType(fileName),
    etag,
    'last-modified': lastModified,
    'accept-ranges': 'bytes',
    'cache-control': FILE_CACHE,
    'x-content-type-options': 'nosniff',
    ...cors('GET, HEAD, OPTIONS'),
  };

  if (url.searchParams.has('download')) {
    headers['content-disposition'] = `attachment; filename*=UTF-8''${encodeURIComponent(fileName)}`;
  }

  const rangeHeader = req.headers.range;
  if (rangeHeader) {
    const range = parseRange(rangeHeader, st.size);
    if (!range) {
      res.writeHead(416, { ...headers, 'content-range': `bytes */${st.size}` });
      return res.end();
    }
    const { start, end } = range;
    headers['content-range'] = `bytes ${start}-${end}/${st.size}`;
    headers['content-length'] = String(end - start + 1);
    res.writeHead(206, headers);
    if (req.method === 'HEAD') return res.end();
    const stream = fs.createReadStream(abs, { start, end });
    stream.on('error', () => res.destroy());
    return stream.pipe(res);
  }

  headers['content-length'] = String(st.size);
  res.writeHead(200, headers);
  if (req.method === 'HEAD') return res.end();
  const stream = fs.createReadStream(abs);
  stream.on('error', () => res.destroy());
  stream.pipe(res);
}

function parseRange(header, size) {
  const m = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!m) return null;
  let start;
  let end;
  if (m[1] === '' && m[2] === '') return null;
  if (m[1] === '') {
    const suffix = Number(m[2]);
    if (!suffix) return null;
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(m[1]);
    end = m[2] === '' ? size - 1 : Math.min(Number(m[2]), size - 1);
  }
  if (Number.isNaN(start) || Number.isNaN(end) || start > end || start >= size) return null;
  return { start, end };
}

function isNotModified(req, etag, mtimeMs) {
  const inm = req.headers['if-none-match'];
  if (inm) {
    const tags = inm.split(',').map((v) => v.trim().replace(/^W\//, ''));
    if (tags.includes('*') || tags.includes(etag)) return true;
  }
  const ims = req.headers['if-modified-since'];
  if (ims) {
    const since = Date.parse(ims);
    if (!Number.isNaN(since) && Math.floor(mtimeMs / 1000) * 1000 <= since) return true;
  }
  return false;
}

/* ------------------------------------------------------------- JSON 接口 ---- */

async function handleApi(req, res, url) {
  let prefix = (url.searchParams.get('prefix') ?? '').replace(/^\/+/, '');
  if (prefix && !prefix.endsWith('/')) prefix += '/';
  if (prefix.includes('..') || prefix.includes('\0')) return sendJson(res, 400, { error: 'bad prefix' });

  const segments = prefix.split('/').filter(Boolean);
  const abs = resolveSafe(segments);
  const st = abs ? await statSafe(abs) : null;

  const sortParam = url.searchParams.get('sort');
  const sort = sortParam === 'size' || sortParam === 'date' ? sortParam : 'name';
  const order = url.searchParams.get('order') === 'desc' ? 'desc' : 'asc';
  const limit = Math.min(Number(url.searchParams.get('limit')) || PER_PAGE, 1000);

  let entries = st && st.isDirectory() ? await listDir(abs, segments) : [];
  entries = sortEntries(entries, sort, order).slice(0, limit);

  return sendJson(
    res,
    200,
    {
      path: `${BASE}/${prefix}`,
      prefix,
      sort,
      order,
      count: entries.length,
      entries: entries.map((e) => withUrl(e)),
    },
    { 'cache-control': LIST_CACHE },
  );
}

/* ------------------------------------------------------------------ 工具 ---- */

function normalizeBase(v) {
  let b = v.trim();
  if (!b || b === '/') return '';
  if (!b.startsWith('/')) b = '/' + b;
  return b.replace(/\/+$/, '');
}

function normalizePath(p) {
  let decoded;
  try {
    decoded = decodeURIComponent(p);
  } catch {
    return null;
  }
  if (decoded.includes('\0')) return null;
  const segments = decoded.split('/').filter((s) => s !== '');
  if (segments.some((s) => s === '.' || s === '..')) return null;
  return {
    path: '/' + segments.join('/'),
    trailingSlash: decoded.endsWith('/') || segments.length === 0,
  };
}

function resolveSafe(segments) {
  const abs = path.resolve(ROOT, ...segments);
  if (abs !== ROOT && !abs.startsWith(ROOT + path.sep)) return null;
  return abs;
}

async function statSafe(abs) {
  try {
    return await fsp.stat(abs);
  } catch {
    return null;
  }
}

async function insideRoot(abs) {
  try {
    const real = await fsp.realpath(abs);
    return real === REAL_ROOT || real.startsWith(REAL_ROOT + path.sep);
  } catch {
    return false;
  }
}

function encodeSegment(s) {
  return encodeURIComponent(s);
}

function encodePath(p) {
  return p
    .split('/')
    .map((seg) => (seg === '' ? '' : encodeSegment(seg)))
    .join('/');
}

function hrefFor(entry) {
  return `${BASE}${encodePath(entry.path)}`;
}

function withUrl(entry) {
  return { ...entry, url: `${BASE}${encodePath(entry.path)}` };
}

function withQuery(base, url, patch) {
  const params = new URLSearchParams(url.search);
  params.delete('json');
  for (const [k, v] of Object.entries(patch)) {
    if (v === null || v === undefined || v === '') params.delete(k);
    else params.set(k, v);
  }
  const qs = params.toString();
  return `${BASE}${encodePath(base)}${qs ? `?${qs}` : ''}`;
}

function nextOrder(current, order, key) {
  return current === key && order === 'asc' ? 'desc' : 'asc';
}

function formatSize(bytes) {
  if (bytes < 1024) return `${bytes} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return `${value >= 100 ? value.toFixed(0) : value.toFixed(2)} ${units[unit]}`;
}

function formatDate(iso) {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso;
  const pad = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function wantsJson(url, req) {
  if (url.searchParams.has('json')) {
    const v = url.searchParams.get('json');
    if (v === '' || v === '1' || v === 'true') return true;
  }
  const accept = req.headers.accept ?? '';
  return accept.includes('application/json') && !accept.includes('text/html');
}

function cors(methods) {
  return {
    'access-control-allow-origin': '*',
    'access-control-allow-methods': methods,
    'access-control-allow-headers': 'range, if-none-match, content-type',
    'access-control-expose-headers': 'content-length, content-range, etag',
  };
}

function send(res, status, body, headers = {}) {
  res.writeHead(status, { 'x-content-type-options': 'nosniff', ...headers });
  res.end(body);
}

function send404(res, title, message) {
  return send(res, 404, renderErrorPage(404, title, message, SITE_TITLE, BASE), {
    'content-type': 'text/html; charset=utf-8',
    'cache-control': 'no-store',
  });
}

function sendJson(res, status, data, extra = {}) {
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    ...cors('GET, HEAD, OPTIONS'),
    ...extra,
  });
  res.end(JSON.stringify(data, null, 2));
}

function redirect(res, location) {
  res.writeHead(301, { location, 'cache-control': 'public, max-age=3600' });
  res.end();
}
