/** 目录页与错误页的 HTML 渲染。所有用户可控内容都必须经过 esc()。 */

export function esc(input) {
  return String(input)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

const STYLE = `
:root{
  --fg:#17233b;--muted:#5c667a;--line:#dfe3e7;--soft:#f6f8fa;
  --accent:#ff5627;--bg:#ffffff;
}
@media (prefers-color-scheme: dark){
  :root{--fg:#e7ecf5;--muted:#95a0b5;--line:#2b3446;--soft:#1a2130;--accent:#ff7a52;--bg:#0f1520;}
}
*{box-sizing:border-box}
body{
  margin:0;padding:20px 20px 30px;background:var(--bg);color:var(--fg);
  font:15px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",Arial,"Helvetica Neue","PingFang SC","Microsoft YaHei",sans-serif;
}
.container{max-width:960px;margin:0 auto}
.topbar{display:flex;align-items:center;justify-content:space-between;gap:16px;flex-wrap:wrap}
.brand{display:flex;align-items:center;gap:10px;font-size:18px;font-weight:600;color:var(--fg);text-decoration:none}
.brand svg{flex:none}
a{color:var(--accent);text-decoration:none}
a:hover{text-decoration:underline}
.path{margin:16px 0 0;padding:14px 0 22px;border-top:1px solid var(--line);font-size:17px;word-break:break-all}
.path ol{display:inline;margin:0;padding:0;list-style:none}
.path li{display:inline}
.path .sep{color:var(--muted);margin:0 4px}
.path .current{color:var(--muted)}
.listing{border:1px solid var(--line);border-radius:8px;overflow:hidden;box-shadow:0 5px 14px -8px rgba(23,35,59,.25)}
.toolbar{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 16px;background:var(--soft);border-bottom:1px solid var(--line);font-size:13px;color:var(--muted);flex-wrap:wrap}
.toolbar .right{display:flex;align-items:center;gap:12px}
.filter{border:1px solid var(--line);background:var(--bg);color:var(--fg);border-radius:6px;padding:5px 9px;font-size:13px;width:190px;outline:none}
.filter:focus{border-color:var(--accent)}
table{width:100%;border-spacing:0;table-layout:fixed}
th,td{padding:9px 16px;border-bottom:1px solid var(--line);text-align:left;vertical-align:middle}
tr:last-child td{border-bottom:0}
th{font-size:12px;letter-spacing:.06em;text-transform:uppercase;color:var(--muted);font-weight:500;background:var(--bg)}
th a{color:inherit}
th a:hover{color:var(--accent);text-decoration:none}
th .arrow{color:var(--accent)}
th.size,td.size{width:110px;text-align:right;white-space:nowrap}
th.date,td.date{width:170px;white-space:nowrap;color:var(--muted);font-size:13px}
td.name{width:auto;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
td.name svg{vertical-align:-4px;margin-right:7px}
td.name a{color:var(--fg)}
tr:hover td{background:var(--soft)}
.up a{color:var(--muted)}
.empty{padding:26px 16px;text-align:center;color:var(--muted)}
.pager{display:flex;justify-content:center;gap:18px;padding:14px 16px;border-top:1px solid var(--line);font-size:14px}
footer{max-width:960px;margin:0 auto;padding:18px 0 0;border-top:1px solid var(--line);margin-top:24px;display:flex;justify-content:space-between;gap:12px;flex-wrap:wrap;font-size:13px;color:var(--muted)}
footer a{color:var(--accent);text-decoration:none}
footer a:hover{text-decoration:underline}
@media (max-width:640px){
  body{padding:14px 12px 24px}
  th.date,td.date{display:none}
  th.size,td.size{width:84px}
  .filter{width:130px}
}
@media (min-width:768px){ body{padding-top:40px} }
`;

const ICON_FOLDER = `<svg width="20" height="20" viewBox="0 0 20 20" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M2.5 6.2c0-.9.7-1.6 1.6-1.6h3l1.7 2h7.1c.9 0 1.6.7 1.6 1.6v6.2c0 .9-.7 1.6-1.6 1.6H4.1c-.9 0-1.6-.7-1.6-1.6V6.2Z" stroke="#5C667A" stroke-width="1.5" stroke-linejoin="round"/></svg>`;

const ICON_FILE = `<svg width="20" height="20" viewBox="0 0 20 20" fill="none" xmlns="http://www.w3.org/2000/svg"><path d="M4 4C4 2.89543 4.89543 2 6 2H11L16 7V16C16 17.1046 15.1046 18 14 18H6C4.89543 18 4 17.1046 4 16V4Z" stroke="#5C667A" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/><path d="M11 2v5h5" stroke="#5C667A" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>`;

function head(title, basePath = '', extra = '') {
  return `<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>${esc(title)}</title>
<link rel="icon" href="${esc(basePath)}/favicon.svg" type="image/svg+xml">
<style>${STYLE}</style>
${extra}
</head>`;
}

function sortHeader(label, key, view) {
  const active = view.sort === key;
  const arrow = active ? (view.order === 'asc' ? ' ↑' : ' ↓') : '';
  return `<a href="${esc(view.sortHrefs[key])}" rel="nofollow">${label}${arrow ? `<span class="arrow">${arrow}</span>` : ''}</a>`;
}

export function renderListing(view) {
  const rows = view.entries
    .map((e) => {
      const icon = e.type === 'directory' ? ICON_FOLDER : ICON_FILE;
      return `<tr data-name="${esc(e.name.toLowerCase())}">
<td class="name" title="${esc(e.title)}">${icon}<a href="${esc(e.href)}">${esc(e.name)}${e.type === 'directory' ? '/' : ''}</a></td>
<td class="size">${esc(e.size)}</td>
<td class="date">${esc(e.date)}</td>
</tr>`;
    })
    .join('\n');

  const parentRow = view.parentHref
    ? `<tr class="up"><td class="name" colspan="3">${ICON_FOLDER}<a href="${esc(view.parentHref)}">..</a></td></tr>`
    : '';

  const body = view.entries.length
    ? `${parentRow}\n${rows}`
    : `${parentRow}<tr><td class="empty" colspan="3">这个目录还是空的。</td></tr>`;

  const pager = view.nextHref || view.prevHref
    ? `<div class="pager">${view.prevHref ? `<a href="${esc(view.prevHref)}" rel="nofollow">← 上一页</a>` : ''}<span>第 ${view.page} / ${view.pages} 页</span>${view.nextHref ? `<a href="${esc(view.nextHref)}" rel="nofollow">下一页 →</a>` : ''}</div>`
    : '';

  return `${head(`${view.path} · ${view.siteTitle}`, view.basePath)}
<body>
<div class="container">
  <div class="topbar">
    <a class="brand" href="${esc(view.basePath)}/">${ICON_FOLDER.replace('#5C667A', 'currentColor')}${esc(view.siteTitle)}</a>
    ${view.jsonHref ? `<a href="${esc(view.jsonHref)}" rel="nofollow">JSON</a>` : ''}
  </div>

  <nav class="path" aria-label="breadcrumb">
    <ol>
      <li><a href="${esc(view.basePath)}/">${esc(view.siteTitle)}</a>${view.crumbs.length ? '<span class="sep">/</span>' : ''}</li>
      ${view.crumbs
        .map((c, i) =>
          i === view.crumbs.length - 1
            ? `<li><span class="current">${esc(c.name)}</span></li>`
            : `<li><a href="${esc(c.href)}">${esc(c.name)}</a><span class="sep">/</span></li>`,
        )
        .join('')}
    </ol>
  </nav>

  <div class="listing">
    <div class="toolbar">
      <span id="count">${view.total} 个项目${view.truncated ? `（本页 ${view.entries.length} 个）` : ''}</span>
      <div class="right">
        <input id="filter" class="filter" type="search" placeholder="筛选当前页…" autocomplete="off" aria-label="筛选当前页">
        <span>${esc(view.path)}</span>
      </div>
    </div>
    <table>
      <thead>
        <tr>
          <th scope="col">${sortHeader('名称', 'name', view)}</th>
          <th scope="col" class="size">${sortHeader('大小', 'size', view)}</th>
          <th scope="col" class="date">${sortHeader('修改时间', 'date', view)}</th>
        </tr>
      </thead>
      <tbody>
${body}
      </tbody>
    </table>
    ${pager}
  </div>
</div>

<footer>
  <span>由 <a href="${esc(view.authorUrl || 'https://github.com/xiviewer')}" target="_blank" rel="noopener noreferrer">${esc(view.author || 'xiviewer')}</a> 提供 · ${esc(view.siteTitle)}</span>
  <span>文件直接由本机磁盘读取</span>
</footer>

<script>
(function () {
  var input = document.getElementById('filter');
  var count = document.getElementById('count');
  if (!input) return;
  var rows = Array.prototype.slice.call(document.querySelectorAll('tbody tr[data-name]'));
  input.addEventListener('input', function () {
    var q = input.value.trim().toLowerCase();
    var shown = 0;
    rows.forEach(function (row) {
      var hit = !q || row.getAttribute('data-name').indexOf(q) !== -1;
      row.hidden = !hit;
      if (hit) shown++;
    });
    if (count) count.textContent = q ? shown + ' / ' + rows.length + ' 个项目' : rows.length + ' 个项目';
  });
})();
</script>
</body>
</html>`;
}

export function renderErrorPage(status, title, message, siteTitle, basePath = '') {
  return `${head(`${status} ${title} · ${siteTitle}`, basePath)}
<body>
<div class="container">
  <div class="topbar">
    <a class="brand" href="${esc(basePath)}/">${ICON_FOLDER.replace('#5C667A', 'currentColor')}${esc(siteTitle)}</a>
  </div>
  <h1 style="font-size:26px;margin:26px 0 8px">${status} ${esc(title)}</h1>
  <p style="color:var(--muted);margin:0 0 22px">${esc(message)}</p>
  <p><a href="${esc(basePath)}/">← 回到根目录</a></p>
</div>
</body>
</html>`;
}
