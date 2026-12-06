// Server Node.js opsional untuk Kilas Studio: menyajikan folder frontend/ sebagai situs statis.
// Frontend memanggil Supabase langsung dari browser, jadi server ini tidak meneruskan API.
// Jalankan: node backend/app.js  (Node.js 18+)
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');

const PORT = Number(process.env.PORT || 3000);
const FRONTEND_DIR = path.resolve(__dirname, '..', 'frontend');
const INDEX_FILE = 'index.html';
const TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.ico': 'image/x-icon',
};

function sendJson(res, status, data) {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
  res.end(JSON.stringify(data));
}

function sendNotFound(res) {
  res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
  res.end('Halaman tidak ditemukan');
}

// Mengembalikan path file di dalam FRONTEND_DIR, atau null jika keluar folder / tidak ada.
function resolveStaticFile(pathname) {
  let relative;
  try {
    relative = decodeURIComponent(pathname).replace(/^\/+/, '');
  } catch {
    return null;
  }
  let absolute = path.resolve(FRONTEND_DIR, relative || INDEX_FILE);
  // Cegah path traversal; pemisah folder ikut dicek agar "frontend-lain" tidak lolos.
  if (absolute !== FRONTEND_DIR && !absolute.startsWith(FRONTEND_DIR + path.sep)) return null;
  try {
    let stat = fs.statSync(absolute);
    if (stat.isDirectory()) {
      absolute = path.join(absolute, INDEX_FILE);
      stat = fs.statSync(absolute);
    }
    return stat.isFile() ? absolute : null;
  } catch {
    return null;
  }
}

function handler(req, res) {
  const url = new URL(req.url, 'http://localhost');

  if (url.pathname === '/api/health') return sendJson(res, 200, { ok: true, service: 'kilas-revenue' });
  if (url.pathname.startsWith('/api/')) {
    return sendJson(res, 404, { message: 'Server ini tidak menyediakan API. Frontend memakai REST Supabase secara langsung.' });
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, { Allow: 'GET, HEAD' });
    return res.end();
  }

  const file = resolveStaticFile(url.pathname);
  if (!file) return sendNotFound(res);

  res.writeHead(200, { 'Content-Type': TYPES[path.extname(file).toLowerCase()] || 'application/octet-stream', 'Cache-Control': 'no-cache' });
  if (req.method === 'HEAD') return res.end();
  fs.createReadStream(file)
    .on('error', () => res.destroy())
    .pipe(res);
}

http.createServer(handler).listen(PORT, () => {
  console.log(`Kilas Studio: http://localhost:${PORT}`);
});
