// Kilas Studio - aplikasi pencatatan pendapatan sewa ruang foto studio (frontend statis, Supabase langsung).
// Dua peran: owner (pemilik) dan admin (staf). Hak akses ditegakkan database; tampilan hanya menyesuaikan.
// Publishable key memang boleh ada di browser; keamanan data ditegakkan oleh RLS di database.
const SUPABASE_URL = 'https://rglyiyqdlzvobglddmqd.supabase.co';
const SUPABASE_KEY = 'sb_publishable_WqvQonmucmniqERcA8m3fQ_-WdcXl0c';
const AUTH_SESSION_KEY = 'kilas-revenue-session';
const BUSINESS_TZ_OFFSET = '+07:00'; // WIB; sama dengan zona waktu di database (Asia/Jakarta)

const $ = (selector) => document.querySelector(selector);
const $$ = (selector) => document.querySelectorAll(selector);

const state = {
  token: null,
  refreshToken: null,
  expiresAt: null,
  email: '',
  setupMissing: false,
  settings: { tax_rate: 0.11, tax_label: 'PPN 11%' },
  me: null,
  rooms: [],
  rules: [],
  requests: [],
  users: [],
  userNames: [],
  customers: [],
  packages: [],
  transactions: [],
  payments: [],
  addons: [],
  accounts: [],
  journals: [],
};

const ACCOUNT_TYPES = { asset: 'Aset', liability: 'Kewajiban', equity: 'Ekuitas', revenue: 'Pendapatan', expense: 'Beban' };
const METHOD_LABELS = { cash: 'Tunai', transfer: 'Transfer bank', qris: 'QRIS', card: 'Kartu debit/kredit', other: 'Lainnya' };

const money = (value) =>
  new Intl.NumberFormat('id-ID', { style: 'currency', currency: 'IDR', maximumFractionDigits: 0 }).format(Number(value) || 0);
const escapeHtml = (value) =>
  String(value ?? '').replace(/[&<>'"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', "'": '&#39;', '"': '&quot;' })[c]);
const first = (value) => (Array.isArray(value) ? value[0] : value);
const roundMoney = (value) => Math.round(value * 100) / 100;

// Tanggal lokal (YYYY-MM-DD). toISOString() memakai UTC sehingga di WIB
// antara 00.00-07.00 tanggalnya mundur satu hari.
function localDate(date = new Date()) {
  const offset = date.getTimezoneOffset() * 60000;
  return new Date(date.getTime() - offset).toISOString().slice(0, 10);
}

function friendlyError(message) {
  if (/invalid login credentials/i.test(message)) return 'Email atau password salah.';
  if (/customers_phone_key|duplicate key.*phone/i.test(message)) return 'Nomor telepon sudah terdaftar untuk pelanggan lain.';
  if (/could not find the .* column|schema cache/i.test(message)) return 'Struktur database belum lengkap. Jalankan migration 202612060004 di Supabase.';
  if (/photobooth_transactions_no_room_overlap|exclusion constraint/i.test(message)) return 'Ruang tersebut sudah dipesan pada jam yang beririsan. Pilih jam atau ruang lain.';
  if (/row-level security|permission denied/i.test(message)) return 'Akses ditolak untuk peran Anda. Hubungi owner jika perubahan ini diperlukan.';
  if (/failed to fetch|networkerror/i.test(message)) return 'Tidak dapat terhubung ke Supabase. Periksa koneksi internet dan pastikan project tidak paused.';
  return message;
}

// ---------------- Sesi & API ----------------

function saveSession(session) {
  state.token = session.access_token;
  state.refreshToken = session.refresh_token || state.refreshToken;
  state.expiresAt = session.expires_at || (session.expires_in ? Math.floor(Date.now() / 1000) + session.expires_in : null);
  state.email = session.user?.email || state.email;
  sessionStorage.setItem(
    AUTH_SESSION_KEY,
    JSON.stringify({ token: state.token, refreshToken: state.refreshToken, expires: state.expiresAt, email: state.email })
  );
}

function clearSession() {
  sessionStorage.removeItem(AUTH_SESSION_KEY);
  Object.assign(state, { token: null, refreshToken: null, expiresAt: null, email: '' });
}

async function rawRequest(path, options = {}) {
  const headers = new Headers(options.headers || {});
  headers.set('apikey', SUPABASE_KEY);
  if (state.token && !options.anonymous) headers.set('Authorization', `Bearer ${state.token}`);
  const hasBody = options.body !== undefined && options.body !== null;
  if (hasBody && !headers.has('Content-Type')) headers.set('Content-Type', 'application/json');
  const response = await fetch(`${SUPABASE_URL}${path}`, {
    method: options.method || 'GET',
    headers,
    body: hasBody ? (typeof options.body === 'string' ? options.body : JSON.stringify(options.body)) : undefined,
  });
  const text = await response.text();
  let payload = null;
  try { payload = text ? JSON.parse(text) : null; } catch { payload = text; }
  return { response, payload };
}

let refreshPromise = null;
async function refreshSession() {
  if (!state.refreshToken) return false;
  refreshPromise ||= (async () => {
    try {
      const { response, payload } = await rawRequest('/auth/v1/token?grant_type=refresh_token', {
        method: 'POST', body: { refresh_token: state.refreshToken }, anonymous: true,
      });
      if (!response.ok) return false;
      saveSession(payload);
      return true;
    } catch {
      return false;
    } finally {
      setTimeout(() => { refreshPromise = null; }, 0);
    }
  })();
  return refreshPromise;
}

async function api(path, options = {}) {
  // Perbarui token yang hampir kedaluwarsa sebelum request.
  if (state.expiresAt && state.expiresAt - 60 < Date.now() / 1000) await refreshSession();
  let { response, payload } = await rawRequest(path, options);
  if (response.status === 401 && !options.anonymous && (await refreshSession())) {
    ({ response, payload } = await rawRequest(path, options));
  }
  if (response.status === 401 && !options.anonymous && !path.startsWith('/auth/')) {
    clearSession();
    showLogin('Sesi berakhir. Silakan masuk kembali.');
    throw new Error('Sesi berakhir.');
  }
  if (!response.ok) {
    const message = payload?.message || payload?.msg || payload?.error_description || payload?.error || `Permintaan gagal (${response.status})`;
    throw new Error(friendlyError(message));
  }
  return payload;
}

async function login(email, password) {
  clearSession();
  const session = await api('/auth/v1/token?grant_type=password', { method: 'POST', body: { email, password }, anonymous: true });
  saveSession({ ...session, user: session.user || { email } });
}

function restoreSession() {
  try {
    const session = JSON.parse(sessionStorage.getItem(AUTH_SESSION_KEY));
    if (!session?.token) return false;
    Object.assign(state, { token: session.token, refreshToken: session.refreshToken || null, expiresAt: session.expires || null, email: session.email || '' });
    // Token kedaluwarsa tetap dipulihkan jika ada refresh token; api() akan memperbaruinya.
    return !session.expires || session.expires > Date.now() / 1000 || Boolean(session.refreshToken);
  } catch {
    return false;
  }
}

async function logout() {
  try { await api('/auth/v1/logout', { method: 'POST' }); } catch {}
  clearSession();
  location.reload();
}

function showToast(message) {
  const toast = $('#toast');
  toast.textContent = message;
  toast.classList.add('visible');
  clearTimeout(showToast.timer);
  showToast.timer = setTimeout(() => toast.classList.remove('visible'), 3200);
}

function showError(selector, message) {
  const element = $(selector);
  element.textContent = message;
  element.hidden = false;
}

// ---------------- Peran pengguna ----------------
// owner : pemilik usaha - semua menu, persetujuan, pengguna, tarif, promo, pajak.
// admin : staf studio - booking, pembayaran, tandai selesai, pelanggan, mengajukan pembatalan/koreksi.
// Tampilan menyesuaikan peran; pembatasan sesungguhnya ditegakkan database (RLS & trigger).

const ROLE_LABELS = { owner: 'Owner', admin: 'Admin' };
const isOwner = () => state.me?.role === 'owner';
const myEmail = () => (state.me?.email || state.email || '').toLowerCase();
const OWNER_VIEWS = ['journals', 'ledger', 'trialbalance', 'reports', 'approvals', 'users'];

function applyRole() {
  const role = state.me?.role || 'admin';
  document.body.dataset.role = role;
  $$('[data-roles]').forEach((element) => {
    element.hidden = !element.dataset.roles.split(' ').includes(role);
  });
  $('#account-name').textContent = state.me?.full_name || myEmail().split('@')[0];
  $('#account-email').textContent = myEmail();
  $('#account-role').textContent = ROLE_LABELS[role];
  $('#account-role').className = `role-badge ${role}`;
  const initial = (state.me?.full_name || myEmail() || 'A').charAt(0).toUpperCase();
  $('#account-avatar').textContent = initial;
  $('#topbar-avatar').textContent = initial;
}

const userName = (email) => {
  if (!email) return 'Sistem';
  const user = state.userNames.find((item) => item.email === email) || state.users.find((item) => item.email === email);
  if (user?.full_name) return user.full_name;
  if (email === myEmail() && state.me?.full_name) return state.me.full_name;
  return email.split('@')[0];
};

// ---------------- Data ----------------

async function loadData() {
  const owner = isOwner();
  const ownerOnly = (path) => (owner ? api(path) : Promise.resolve([]));
  const [customers, packages, rooms, transactions, payments, addons, accounts, journals, lines, rules, requests, users, setupCheck, settings, userNames] = await Promise.all([
    api('/rest/v1/customers?select=id,full_name,phone,address&order=full_name.asc'),
    api('/rest/v1/photobooth_packages?select=*&active=eq.true&order=price.asc'),
    api('/rest/v1/studio_rooms?select=id,code,name,hourly_rate,capacity,active&order=hourly_rate.asc'),
    api('/rest/v1/photobooth_transactions?select=*,customer:customers(id,full_name,phone),package:photobooth_packages(id,name)&order=transaction_date.desc,created_at.desc'),
    api('/rest/v1/photobooth_payments?select=*,transaction:photobooth_transactions(id,transaction_number,customer:customers(full_name))&order=payment_date.desc,created_at.desc'),
    api('/rest/v1/photobooth_addons?select=*&active=eq.true&order=name.asc'),
    api('/rest/v1/photobooth_accounts?select=*&order=code.asc'),
    ownerOnly('/rest/v1/photobooth_journals?select=*&order=journal_date.desc,created_at.desc'),
    ownerOnly('/rest/v1/photobooth_journal_lines?select=*,account:photobooth_accounts(code,name)'),
    api('/rest/v1/discount_rules?select=*&order=active.desc,code.asc'),
    api('/rest/v1/approval_requests?select=*,transaction:photobooth_transactions(id,transaction_number,paid_amount,total_amount,service_status,event_start,event_end,event_date,duration_minutes,customer:customers(full_name),package:photobooth_packages(name))&order=requested_at.desc'),
    ownerOnly('/rest/v1/app_users?select=*&order=role.desc,created_at.asc'),
    // Kolom event_start & recorded_by hanya ada setelah migration 202612060004 dijalankan.
    api('/rest/v1/photobooth_transactions?select=event_start,recorded_by&limit=1').then(() => true).catch(() => false),
    api('/rest/v1/app_settings?select=*&limit=1').catch(() => []),
    api('/rest/v1/rpc/list_user_names', { method: 'POST', body: {} }).catch(() => []),
  ]);
  if (settings[0]) state.settings = { ...settings[0], tax_rate: Number(settings[0].tax_rate), dp_percent: Number(settings[0].dp_percent ?? 50) };

  const linesByJournal = new Map();
  for (const line of lines) {
    if (!linesByJournal.has(line.journal_id)) linesByJournal.set(line.journal_id, []);
    linesByJournal.get(line.journal_id).push({ ...line, account: first(line.account) });
  }
  for (const list of linesByJournal.values()) list.sort((a, b) => Number(b.debit) - Number(a.debit));

  Object.assign(state, {
    customers,
    packages,
    rooms,
    transactions: transactions.map((row) => ({ ...row, customer: first(row.customer), package: first(row.package) })),
    payments: payments.map((row) => {
      const transaction = first(row.transaction);
      return { ...row, transaction: transaction ? { ...transaction, customer: first(transaction.customer) } : null };
    }),
    addons,
    accounts,
    journals: journals.map((journal) => ({ ...journal, lines: linesByJournal.get(journal.id) || [] })),
    rules,
    requests: requests.map((row) => {
      const transaction = first(row.transaction);
      return { ...row, transaction: transaction ? { ...transaction, customer: first(transaction.customer), package: first(transaction.package) } : null };
    }),
    users,
    userNames: userNames || [],
    setupMissing: !setupCheck,
  });
  renderAll();
}

function statusClass(status) {
  if (status === 'Lunas' || status === 'Selesai' || status === 'approved') return 'lunas';
  if (status === 'Dibayar Sebagian' || status === 'pending') return 'partial';
  if (status === 'Dikembalikan' || status === 'Dibatalkan' || status === 'rejected') return 'cancelled';
  return 'waiting';
}

const isCancelled = (transaction) => transaction.service_status === 'Dibatalkan';
// Piutang usaha (akun 1101) hanya timbul setelah jasa diberikan (sesi selesai).
const isAccountsReceivable = (item) => item.service_status === 'Selesai' && Number(item.receivable_amount) > 0;
const isUpcomingBill = (item) => item.service_status === 'Menunggu Pelaksanaan' && Number(item.receivable_amount) > 0;
const SERVICE_LABELS = { 'Menunggu Pelaksanaan': 'Terjadwal', Selesai: 'Sesi selesai', Dibatalkan: 'Dibatalkan' };
const REQUEST_LABELS = { pending: 'Menunggu', approved: 'Disetujui', rejected: 'Ditolak' };
const requestKindLabel = (request) => (request.kind === 'cancel'
  ? `Pembatalan (${request.settlement === 'refund' ? 'refund' : 'DP hangus'})`
  : 'Koreksi data');
const pendingRequestFor = (transactionId, kind) => state.requests.find((request) =>
  request.transaction_id === transactionId && request.status === 'pending' && (!kind || request.kind === kind));

const timeFormat = new Intl.DateTimeFormat('id-ID', { timeZone: 'Asia/Jakarta', hour: '2-digit', minute: '2-digit' });
const dateFormat = new Intl.DateTimeFormat('id-ID', { timeZone: 'Asia/Jakarta', day: 'numeric', month: 'short', year: 'numeric' });
const dateTimeFormat = new Intl.DateTimeFormat('id-ID', { timeZone: 'Asia/Jakarta', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' });
const monthFormat = new Intl.DateTimeFormat('id-ID', { month: 'short', year: '2-digit' });

function sessionLabel(item) {
  if (item.event_start) {
    const start = new Date(item.event_start);
    const end = new Date(item.event_end || start.getTime() + item.duration_minutes * 60000);
    return `${dateFormat.format(start)}, ${timeFormat.format(start)}-${timeFormat.format(end)} WIB`;
  }
  return item.event_date ? dateFormat.format(new Date(`${item.event_date}T00:00:00${BUSINESS_TZ_OFFSET}`)) : '-';
}
const sessionEnded = (item) => (item.event_end ? new Date(item.event_end) <= new Date() : (!item.event_date || item.event_date < localDate()));
const sum = (rows, pick) => rows.reduce((total, row) => total + Number(pick(row) || 0), 0);

// ---------------- Render ----------------

function renderAll() {
  applyRole();
  if (isOwner()) renderOwnerDashboard(); else renderAdminDashboard();
  renderBadges();
  renderTransactions();
  renderPayments();
  renderReceivables();
  renderMasters();
  renderSettings();
  renderProfileForm();
  renderOptions();
  renderSetupStatus();
  if (isOwner()) {
    renderJournals();
    renderLedger();
    renderTrialBalance();
    renderReport();
    renderApprovals();
    renderUsers();
  }
  if (window.lucide) window.lucide.createIcons();
}

function renderSetupStatus() {
  const warning = $('#setup-warning');
  const messages = [];
  if (state.setupMissing) messages.push('Migration akuntansi belum dijalankan. Jalankan <code>supabase/migrations/202612060004_repair_accounting_sql.sql</code> di SQL Editor.');
  if (!state.accounts.length || !state.packages.length) messages.push('Data akun atau ruang kosong. Jalankan <code>backend/schema.sql</code>.');
  warning.hidden = messages.length === 0;
  warning.innerHTML = messages.length ? `<strong>Setup database belum lengkap</strong>${messages.map((m) => `<span>${m}</span>`).join('')}` : '';
}

function renderBadges() {
  const receivables = state.transactions.filter(isAccountsReceivable).length;
  $('#nav-receivable-count').textContent = receivables;
  $('#nav-receivable-count').hidden = receivables === 0;
  const pending = state.requests.filter((request) => request.status === 'pending').length;
  $('#nav-approval-count').textContent = pending;
  $('#nav-approval-count').hidden = !isOwner() || pending === 0;
  const needsComplete = state.transactions.filter((item) => item.service_status === 'Menunggu Pelaksanaan' && sessionEnded(item)).length;
  $('#bell-dot').hidden = (isOwner() ? pending : needsComplete + receivables) === 0;
}

function developStrip(container) {
  const strip = container.querySelector('.strip');
  if (strip && !strip.dataset.developed) {
    strip.dataset.developed = '1';
    strip.classList.add('developing');
  }
}

function recentRow(item) {
  return `<button type="button" class="recent-row" data-detail="${item.id}">
      <span class="avatar">${escapeHtml((item.customer?.full_name || '?').charAt(0).toUpperCase())}</span>
      <div class="recent-main"><strong>${escapeHtml(item.customer?.full_name || '-')}</strong><small>${escapeHtml(item.package?.name || '-')}, ${escapeHtml(sessionLabel(item))}</small></div>
      <div class="recent-meta"><b>${money(item.total_amount)}</b><span class="status ${statusClass(item.payment_status)}">${escapeHtml(item.payment_status)}</span></div>
    </button>`;
}

function renderOwnerDashboard() {
  // Pendapatan diakui hanya dari revenue_recognized (terisi saat jurnal pengakuan diposting).
  const recognized = sum(state.transactions, (item) => item.revenue_recognized);
  const received = sum(state.payments.filter((item) => item.status === 'received'), (item) => item.amount);
  const receivable = sum(state.transactions.filter(isAccountsReceivable), (item) => item.receivable_amount);
  const upcoming = sum(state.transactions.filter(isUpcomingBill), (item) => item.receivable_amount);
  $('#recognized-revenue').textContent = money(recognized);
  $('#received-cash').textContent = money(received);
  $('#receivable-total').textContent = money(receivable);
  $('#receivable-note').textContent = upcoming ? `Belum termasuk ${money(upcoming)} tagihan sesi terjadwal` : 'Sesi selesai yang belum lunas';
  $('#transaction-count').textContent = state.transactions.filter((item) => item.service_status === 'Menunggu Pelaksanaan').length;

  // Tren 6 bulan dari jurnal: pendapatan sewa/jasa - diskon + pendapatan pembatalan.
  const months = [];
  const now = new Date();
  for (let i = 5; i >= 0; i -= 1) months.push(new Date(now.getFullYear(), now.getMonth() - i, 1));
  const keyOf = (date) => `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}`;
  const totals = new Map(months.map((month) => [keyOf(month), 0]));
  for (const journal of state.journals) {
    const key = journal.journal_date.slice(0, 7);
    if (!totals.has(key)) continue;
    for (const line of journal.lines) {
      const code = line.account?.code;
      if (['4001', '4101', '4102', '4901'].includes(code)) totals.set(key, totals.get(key) + Number(line.credit) - Number(line.debit));
      if (code === '4201') totals.set(key, totals.get(key) - Number(line.debit) + Number(line.credit));
    }
  }
  const max = Math.max(1, ...totals.values());
  $('#revenue-trend').innerHTML = months.map((month, index) => {
    const value = totals.get(keyOf(month));
    const current = index === months.length - 1;
    return `<div class="trend-bar${current ? ' current' : ''}" title="${monthFormat.format(month)}: ${money(value)}">
        <span class="trend-value">${value ? money(value).replace('Rp', '').trim() : '-'}</span>
        <span class="trend-fill" style="height:${Math.max(2, (value / max) * 100)}%"></span>
        <span class="trend-label">${monthFormat.format(month)}</span>
      </div>`;
  }).join('');

  const pending = state.requests.filter((request) => request.status === 'pending');
  $('#owner-approvals-mini').innerHTML = pending.slice(0, 4).map((request) => `<button type="button" class="mini-request" data-open-view="approvals">
      <span class="status partial">${escapeHtml(requestKindLabel(request))}</span>
      <strong>${escapeHtml(request.transaction?.transaction_number || '-')} - ${escapeHtml(request.transaction?.customer?.full_name || '-')}</strong>
      <small>Diajukan ${escapeHtml(userName(request.requested_by))}, ${dateTimeFormat.format(new Date(request.requested_at))}</small>
    </button>`).join('') || '<div class="empty-state small"><strong>Tidak ada pengajuan</strong><span>Pengajuan pembatalan atau koreksi dari admin akan muncul di sini.</span></div>';

  const statuses = [['Lunas', 'paid'], ['Dibayar Sebagian', 'partial'], ['Belum Dibayar', 'unpaid'], ['Dibatalkan', 'refunded']];
  const counts = statuses.map(([name, key]) => [name, key, state.transactions.filter((item) =>
    name === 'Dibatalkan' ? isCancelled(item) : !isCancelled(item) && item.payment_status === name).length]);
  const totalCount = counts.reduce((total, [, , count]) => total + count, 0);
  $('#payment-status-summary').innerHTML = totalCount
    ? `<div class="stacked-bar" role="img" aria-label="${counts.map(([n, , c]) => `${n} ${c}`).join(', ')}">${counts
        .filter(([, , count]) => count > 0)
        .map(([name, key, count]) => `<span class="seg ${key}" style="flex-grow:${count}" title="${name}: ${count}"></span>`).join('')}</div>
      <ul class="legend">${counts.map(([name, key, count]) => `<li><i class="dot ${key}"></i><span>${name}</span><b>${count}</b></li>`).join('')}</ul>`
    : '<div class="empty-state small"><strong>Belum ada transaksi</strong></div>';

  const byPackage = new Map();
  for (const item of state.transactions.filter((t) => Number(t.revenue_recognized) > 0)) {
    const name = item.package?.name || 'Tanpa ruang';
    const entry = byPackage.get(name) || { count: 0, total: 0 };
    entry.count += 1;
    entry.total += Number(item.revenue_recognized);
    byPackage.set(name, entry);
  }
  const packageRows = [...byPackage.entries()].sort((a, b) => b[1].total - a[1].total);
  const maxPackage = packageRows[0]?.[1].total || 1;
  $('#package-revenue').innerHTML = packageRows.map(([name, entry]) => `<div class="bar-row">
      <div class="bar-text"><strong>${escapeHtml(name)}</strong><span>${entry.count} sesi selesai</span><b>${money(entry.total)}</b></div>
      <div class="bar-track"><span style="width:${Math.max(4, (entry.total / maxPackage) * 100)}%"></span></div>
    </div>`).join('') || '<div class="empty-state small"><strong>Belum ada pendapatan diakui</strong></div>';

  $('#recent-transactions').innerHTML = state.transactions.slice(0, 6).map(recentRow).join('')
    || '<div class="empty-state"><strong>Belum ada transaksi</strong><span>Klik "Transaksi baru" untuk mencatat sesi foto pertama.</span></div>';
  developStrip($('#dash-owner'));
}

function renderAdminDashboard() {
  const today = localDate();
  const myPayments = state.payments.filter((payment) => payment.recorded_by === myEmail() && payment.payment_date === today && payment.status === 'received');
  $('#my-cash-today').textContent = money(sum(myPayments, (payment) => payment.amount));
  $('#today-label').textContent = dateFormat.format(new Date());

  const todaySessions = state.transactions
    .filter((item) => item.event_date === today && !isCancelled(item))
    .sort((a, b) => String(a.event_start).localeCompare(String(b.event_start)));
  $('#today-session-count').textContent = todaySessions.length;
  const now = new Date();
  $('#today-schedule').innerHTML = state.packages.map((room) => {
    const sessions = todaySessions.filter((item) => item.package_id === room.id);
    return `<div class="schedule-room">
        <div class="schedule-room-name"><strong>${escapeHtml(room.name)}</strong><small>${sessions.length} sesi</small></div>
        <div class="schedule-slots">${sessions.map((item) => {
          const start = new Date(item.event_start);
          const end = new Date(item.event_end);
          const phase = item.service_status === 'Selesai' ? 'done' : now >= start && now < end ? 'live' : now >= end ? 'late' : 'next';
          const phaseLabel = { done: 'Selesai', live: 'Berlangsung', late: 'Belum ditandai selesai', next: 'Akan datang' }[phase];
          return `<button type="button" class="slot ${phase}" data-detail="${item.id}">
              <b>${timeFormat.format(start)}-${timeFormat.format(end)}</b>
              <span>${escapeHtml(item.customer?.full_name || '-')}</span>
              <small>${phaseLabel}${Number(item.receivable_amount) > 0 ? `, sisa ${money(item.receivable_amount)}` : ''}</small>
            </button>`;
        }).join('') || '<span class="slot-empty">Kosong</span>'}</div>
      </div>`;
  }).join('');

  const needComplete = state.transactions.filter((item) => item.service_status === 'Menunggu Pelaksanaan' && sessionEnded(item));
  $('#need-complete-count').textContent = needComplete.length;
  $('#need-complete-list').innerHTML = needComplete.slice(0, 6).map(recentRow).join('')
    || '<div class="empty-state small"><strong>Semua sesi sudah ditandai</strong><span>Sesi yang sudah lewat akan muncul di sini.</span></div>';

  const receivables = state.transactions.filter(isAccountsReceivable);
  $('#ar-count').textContent = receivables.length;
  $('#ar-sum').textContent = `Total ${money(sum(receivables, (item) => item.receivable_amount))}`;

  const methods = ['cash', 'transfer', 'qris', 'card', 'other'];
  const rows = methods.map((method) => {
    const list = myPayments.filter((payment) => payment.method === method);
    return { method, count: list.length, total: sum(list, (payment) => payment.amount) };
  }).filter((row) => row.count > 0);
  $('#my-cash-breakdown').innerHTML = rows.length
    ? `<table class="statement compact"><tbody>${rows.map((row) => `<tr><td>${METHOD_LABELS[row.method]}<small>${row.count} pembayaran</small></td><td class="numeric">${money(row.total)}</td></tr>`).join('')}
        <tr class="total"><td>Total diterima</td><td class="numeric">${money(sum(rows, (row) => row.total))}</td></tr></tbody></table>`
    : '<div class="empty-state small"><strong>Belum ada pembayaran hari ini</strong><span>Pembayaran yang Anda catat hari ini akan direkap di sini.</span></div>';

  const mine = state.requests.slice(0, 5);
  $('#my-requests').innerHTML = mine.map((request) => `<div class="mini-request static">
      <span class="status ${statusClass(request.status)}">${REQUEST_LABELS[request.status]}</span>
      <strong>${escapeHtml(requestKindLabel(request))}: ${escapeHtml(request.transaction?.transaction_number || '-')}</strong>
      <small>${request.decision_note ? `Catatan owner: ${escapeHtml(request.decision_note)}` : escapeHtml(request.reason)}</small>
    </div>`).join('') || '<div class="empty-state small"><strong>Belum ada pengajuan</strong><span>Ajukan pembatalan atau koreksi dari detail transaksi.</span></div>';
  developStrip($('#dash-admin'));
}

function transactionActions(item) {
  const buttons = [`<button type="button" class="table-action" data-detail="${item.id}">Detail</button>`];
  if (!isCancelled(item) && Number(item.receivable_amount) > 0) buttons.push(`<button type="button" class="table-action" data-pay="${item.id}">Bayar</button>`);
  if (item.service_status === 'Menunggu Pelaksanaan' && sessionEnded(item)) buttons.push(`<button type="button" class="table-action" data-complete="${item.id}">Selesai</button>`);
  return `<div class="action-stack">${buttons.join('')}</div>`;
}

function renderTransactions() {
  const query = $('#transaction-search').value.trim().toLowerCase();
  const filter = $('#payment-filter').value;
  const rows = state.transactions.filter((item) =>
    `${item.customer?.full_name || ''} ${item.transaction_number || ''}`.toLowerCase().includes(query) &&
    (filter === 'all' || item.payment_status === filter));
  $('#transactions-body').innerHTML = rows.map((item) => {
    const pending = pendingRequestFor(item.id);
    return `<tr>
      <td><button type="button" class="link-button" data-detail="${item.id}">${escapeHtml(item.transaction_number)}</button><small>${escapeHtml(item.transaction_date)}, oleh ${escapeHtml(userName(item.recorded_by))}</small></td>
      <td>${escapeHtml(item.customer?.full_name || '-')}<small>${escapeHtml(item.event_type)}</small></td>
      <td class="session-cell"><strong>${escapeHtml(item.package?.name || '-')}</strong><small>${escapeHtml(sessionLabel(item))}</small></td>
      <td class="numeric">${money(item.total_amount)}${Number(item.discount_amount) > 0 ? `<small>promo -${money(item.discount_amount)}</small>` : ''}</td>
      <td class="numeric">${money(item.paid_amount)}</td>
      <td class="numeric">${money(item.receivable_amount)}</td>
      <td><span class="status ${statusClass(item.payment_status)}">${escapeHtml(item.payment_status)}</span><small>${escapeHtml(SERVICE_LABELS[item.service_status] || item.service_status)}${item.cancellation_reason ? `: ${escapeHtml(item.cancellation_reason)}` : ''}</small>${pending ? `<small class="pending-flag">Pengajuan ${escapeHtml(requestKindLabel(pending).toLowerCase())} menunggu</small>` : ''}</td>
      <td class="actions">${transactionActions(item)}</td>
    </tr>`;
  }).join('') || '<tr><td colspan="8"><div class="empty-state"><strong>Belum ada transaksi</strong><span>Tambahkan sesi foto pertama.</span></div></td></tr>';
}

function renderPayments() {
  const method = $('#payment-method-filter').value;
  const recorder = $('#payment-recorder-filter').value;
  const rows = state.payments.filter((payment) => (method === 'all' || payment.method === method)
    && (recorder === 'all' || payment.recorded_by === myEmail()));
  $('#payments-body').innerHTML = rows.map((payment) => `<tr>
      <td><button type="button" class="link-button" data-receipt="${payment.id}" title="Lihat kuitansi">${escapeHtml(payment.payment_number)}</button></td>
      <td>${escapeHtml(payment.payment_date)}</td>
      <td><button type="button" class="link-button" data-detail="${payment.transaction_id}">${escapeHtml(payment.transaction?.transaction_number || '-')}</button></td>
      <td>${escapeHtml(payment.transaction?.customer?.full_name || '-')}</td>
      <td>${escapeHtml(METHOD_LABELS[payment.method] || payment.method)}${Number(payment.fee_amount) > 0 ? `<small>MDR ${money(payment.fee_amount)}</small>` : ''}</td>
      <td>${escapeHtml(userName(payment.recorded_by))}</td>
      <td><span class="status ${payment.status === 'refunded' ? 'cancelled' : 'lunas'}">${payment.status === 'refunded' ? 'Dikembalikan' : 'Diterima'}</span></td>
      <td class="numeric">${money(payment.amount)}</td>
    </tr>`).join('') || '<tr><td colspan="8"><div class="empty-state"><strong>Belum ada pembayaran</strong></div></td></tr>';
}

function renderReceivables() {
  const today = new Date(`${localDate()}T00:00:00${BUSINESS_TZ_OFFSET}`);
  const ageDays = (item) => Math.max(0, Math.round((today - new Date(`${item.event_date || item.transaction_date}T00:00:00${BUSINESS_TZ_OFFSET}`)) / 86400000));
  const ageClass = (days) => (days > 30 ? 'cancelled' : days > 14 ? 'partial' : 'waiting');
  const row = (item, statusCell) => `<tr>
      <td><strong>${escapeHtml(item.customer?.full_name || '-')}</strong><small>${escapeHtml(item.customer?.phone || '')}</small></td>
      <td><button type="button" class="link-button" data-detail="${item.id}">${escapeHtml(item.transaction_number)}</button><small>${escapeHtml(item.package?.name || '-')}, ${escapeHtml(sessionLabel(item))}</small></td>
      <td class="numeric">${money(item.total_amount)}</td>
      <td class="numeric">${money(item.paid_amount)}</td>
      <td class="numeric"><strong>${money(item.receivable_amount)}</strong></td>
      <td>${statusCell}</td>
      <td class="actions"><div class="action-stack"><button type="button" class="table-action" data-invoice="${item.id}">Tagih</button><button type="button" class="table-action" data-pay="${item.id}">Bayar</button></div></td>
    </tr>`;

  const receivables = state.transactions.filter(isAccountsReceivable).sort((a, b) => ageDays(b) - ageDays(a));
  $('#receivables-total').textContent = money(sum(receivables, (item) => item.receivable_amount));
  $('#receivables-body').innerHTML = receivables.map((item) => {
    const days = ageDays(item);
    return row(item, `<span class="status ${ageClass(days)}">${days} hari</span>`);
  }).join('') || '<tr><td colspan="7"><div class="empty-state small"><strong>Tidak ada piutang usaha</strong><span>Semua sesi yang sudah selesai telah lunas.</span></div></td></tr>';

  const upcoming = state.transactions.filter(isUpcomingBill).sort((a, b) => String(a.event_start || a.event_date).localeCompare(String(b.event_start || b.event_date)));
  $('#upcoming-total').textContent = money(sum(upcoming, (item) => item.receivable_amount));
  $('#upcoming-body').innerHTML = upcoming.map((item) => row(item, `<span class="status ${statusClass(item.payment_status)}">${escapeHtml(item.payment_status)}</span>`)).join('')
    || '<tr><td colspan="7"><div class="empty-state small"><strong>Tidak ada tagihan sesi terjadwal</strong></div></td></tr>';
}

const ruleLabel = (rule) => (rule.kind === 'percent' ? `${Number(rule.value)}%` : money(rule.value));
function ruleUsable(rule, date = localDate()) {
  return rule.active && (!rule.valid_from || date >= rule.valid_from) && (!rule.valid_until || date <= rule.valid_until);
}

function renderMasters() {
  $('#customer-list').innerHTML = state.customers.map((customer) => `<div class="master-row"><div><strong>${escapeHtml(customer.full_name)}</strong><small>${escapeHtml(customer.phone)}${customer.address ? `<br>${escapeHtml(customer.address)}` : ''}</small></div></div>`).join('') || '<div class="empty-state"><strong>Belum ada pelanggan</strong></div>';
  $('#customer-count').textContent = `${state.customers.length} pelanggan`;

  // Ruang & tarif: owner dapat mengubah tarif per jam (tersimpan di studio_rooms, otomatis tersalin ke paket).
  $('#room-note').textContent = isOwner() ? 'Ubah tarif lalu simpan; berlaku untuk transaksi baru' : 'Tarif per jam (ditetapkan owner)';
  $('#package-list').innerHTML = state.packages.map((item) => {
    const room = state.rooms.find((r) => r.id === item.room_id);
    const price = isOwner() && room
      ? `<form class="rate-form" data-room="${room.id}"><label class="sr-only" for="rate-${room.id}">Tarif ${escapeHtml(item.name)}</label><span class="muted-text">Rp</span><input id="rate-${room.id}" name="rate" type="number" min="1000" step="1000" value="${Number(room.hourly_rate)}" required><button type="submit" class="table-action">Simpan</button></form>`
      : `<b>${money(item.price)}<small>per jam</small></b>`;
    return `<div class="master-row"><div><strong>${escapeHtml(item.name)}</strong><small>${escapeHtml(item.description)}</small></div>${price}</div>`;
  }).join('') || '<div class="empty-state"><strong>Belum ada ruang</strong></div>';

  $('#promo-note').textContent = isOwner() ? 'Admin hanya dapat memakai promo aktif' : 'Ditetapkan owner';
  $('#promo-list').innerHTML = state.rules.map((rule) => `<div class="master-row${rule.active ? '' : ' inactive'}">
      <div><strong><span class="code">${escapeHtml(rule.code)}</span>${escapeHtml(rule.name)}</strong>
        <small>${ruleLabel(rule)}${rule.min_duration_minutes ? `, minimal ${rule.min_duration_minutes} menit` : ''}${rule.valid_until ? `, sampai ${escapeHtml(rule.valid_until)}` : ''}${rule.active ? '' : ' (nonaktif)'}</small></div>
      ${isOwner() ? `<button type="button" class="table-action${rule.active ? ' danger' : ''}" data-toggle-rule="${rule.id}" data-active="${rule.active}">${rule.active ? 'Nonaktifkan' : 'Aktifkan'}</button>` : `<b>${ruleLabel(rule)}</b>`}
    </div>`).join('') || '<div class="empty-state small"><strong>Belum ada promo</strong></div>';

  $('#addon-list').innerHTML = state.addons.map((item) => `<div class="master-row"><div><strong>${escapeHtml(item.name)}</strong><small>${escapeHtml(item.description)}</small></div><b>${money(item.price)}</b></div>`).join('') || '<div class="empty-state"><strong>Belum ada layanan tambahan</strong></div>';
  $('#account-list').innerHTML = state.accounts.map((item) => `<div class="master-row"><div><strong><span class="code">${escapeHtml(item.code)}</span>${escapeHtml(item.name)}</strong><small>${ACCOUNT_TYPES[item.type] || escapeHtml(item.type)}${item.is_contra ? ' (kontra)' : ''}, saldo normal ${escapeHtml(item.normal_balance)}</small></div></div>`).join('') || '<div class="empty-state"><strong>Belum ada akun</strong></div>';
}

function renderOptions() {
  const packageSelect = $('#transaction-form [name="package_id"]');
  const selectedPackage = packageSelect.value;
  packageSelect.innerHTML = state.packages.map((item) => `<option value="${item.id}" data-price="${item.price}" data-duration="${item.duration_minutes}">${escapeHtml(item.name)} (${money(item.price)}/jam)</option>`).join('');
  if (selectedPackage) packageSelect.value = selectedPackage;
  const customerSelect = $('#transaction-form [name="customer_id"]');
  const selectedCustomer = customerSelect.value;
  customerSelect.innerHTML = state.customers.map((item) => `<option value="${item.id}">${escapeHtml(item.full_name)} (${escapeHtml(item.phone)})</option>`).join('');
  if (selectedCustomer) customerSelect.value = selectedCustomer;
  const ruleSelect = $('#transaction-form [name="discount_rule_id"]');
  const selectedRule = ruleSelect.value;
  ruleSelect.innerHTML = '<option value="">Tanpa promo</option>' + state.rules.filter((rule) => ruleUsable(rule))
    .map((rule) => `<option value="${rule.id}">${escapeHtml(rule.code)} - ${escapeHtml(rule.name)} (${ruleLabel(rule)})</option>`).join('');
  if (selectedRule) ruleSelect.value = selectedRule;
}

// ---------------- Persetujuan & pengguna (owner) ----------------

function renderApprovals() {
  const pending = state.requests.filter((request) => request.status === 'pending');
  $('#approvals-pending').innerHTML = pending.map((request) => {
    const trx = request.transaction || {};
    return `<article class="approval-card">
        <div class="approval-main">
          <span class="status partial">${escapeHtml(requestKindLabel(request))}</span>
          <h3><button type="button" class="link-button" data-detail="${request.transaction_id}">${escapeHtml(trx.transaction_number || '-')}</button> - ${escapeHtml(trx.customer?.full_name || '-')}</h3>
          <p>${escapeHtml(trx.package?.name || '-')}, ${escapeHtml(trx.event_start ? sessionLabel(trx) : '-')}. Sudah dibayar ${money(trx.paid_amount)} dari ${money(trx.total_amount)}.</p>
          <blockquote>${escapeHtml(request.reason)}</blockquote>
          <small>Diajukan ${escapeHtml(userName(request.requested_by))}, ${dateTimeFormat.format(new Date(request.requested_at))}</small>
        </div>
        <form class="approval-decision" data-request="${request.id}">
          <label>Catatan keputusan<input name="note" placeholder="Wajib diisi jika menolak"></label>
          <div class="approval-buttons">
            <button type="submit" name="decision" value="reject" class="secondary">Tolak</button>
            <button type="submit" name="decision" value="approve" class="primary">${request.kind === 'cancel' ? 'Setujui & batalkan' : 'Tandai sudah dikoreksi'}</button>
          </div>
        </form>
      </article>`;
  }).join('') || '<div class="panel empty-state small"><strong>Tidak ada pengajuan yang menunggu</strong><span>Semua pengajuan admin sudah diputuskan.</span></div>';

  const history = state.requests.filter((request) => request.status !== 'pending');
  $('#approvals-history').innerHTML = history.map((request) => `<tr>
      <td>${dateTimeFormat.format(new Date(request.requested_at))}<small>oleh ${escapeHtml(userName(request.requested_by))}</small></td>
      <td><button type="button" class="link-button" data-detail="${request.transaction_id}">${escapeHtml(request.transaction?.transaction_number || '-')}</button><small>${escapeHtml(request.transaction?.customer?.full_name || '-')}</small></td>
      <td>${escapeHtml(requestKindLabel(request))}</td>
      <td>${escapeHtml(request.reason)}</td>
      <td><span class="status ${statusClass(request.status)}">${REQUEST_LABELS[request.status]}</span><small>${request.decided_at ? dateTimeFormat.format(new Date(request.decided_at)) : ''}</small></td>
      <td>${escapeHtml(request.decision_note || '-')}</td>
    </tr>`).join('') || '<tr><td colspan="6"><div class="empty-state small"><strong>Belum ada riwayat</strong></div></td></tr>';
}

function renderUsers() {
  $('#user-list').innerHTML = state.users.map((user) => {
    const self = user.email === myEmail();
    const trxCount = state.transactions.filter((item) => item.recorded_by === user.email).length;
    return `<div class="master-row${user.active ? '' : ' inactive'}">
        <div><strong>${escapeHtml(user.full_name || user.email.split('@')[0])} <span class="role-badge ${user.role}">${ROLE_LABELS[user.role]}</span></strong>
          <small>${escapeHtml(user.email)}. ${trxCount} transaksi dicatat${user.active ? '' : '. Nonaktif'}</small></div>
        ${user.role === 'owner' || self ? '' : `<button type="button" class="table-action${user.active ? ' danger' : ''}" data-toggle-user="${escapeHtml(user.email)}" data-active="${user.active}">${user.active ? 'Nonaktifkan' : 'Aktifkan'}</button>`}
      </div>`;
  }).join('') || '<div class="empty-state small"><strong>Belum ada pengguna</strong></div>';
}

async function submitDecision(event) {
  event.preventDefault();
  const form = event.target.closest('form');
  const approve = event.submitter?.value === 'approve';
  const note = new FormData(form).get('note');
  if (!approve && !String(note || '').trim()) { showToast('Tuliskan alasan penolakan.'); return; }
  if (approve && !confirm('Setujui pengajuan ini? Pembatalan akan langsung memproses refund atau DP hangus beserta jurnalnya.')) return;
  form.querySelectorAll('button').forEach((button) => { button.disabled = true; });
  try {
    await api('/rest/v1/rpc/decide_approval_request', { method: 'POST', body: { p_request_id: form.dataset.request, p_approve: approve, p_note: note || null } });
    await loadData();
    showToast(approve ? 'Pengajuan disetujui' : 'Pengajuan ditolak');
  } catch (error) {
    showToast(error.message);
    form.querySelectorAll('button').forEach((button) => { button.disabled = false; });
  }
}

async function submitUser(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  try {
    await api('/rest/v1/app_users', { method: 'POST', headers: { Prefer: 'return=minimal' },
      body: { email: String(form.get('email')).trim().toLowerCase(), full_name: String(form.get('full_name')).trim(), role: 'admin' } });
    formElement.reset();
    await loadData();
    showToast('Admin ditambahkan');
  } catch (error) {
    showToast(/duplicate|app_users_pkey/i.test(error.message) ? 'Email tersebut sudah terdaftar.' : error.message);
  }
}

async function toggleUser(email, active) {
  if (!confirm(active ? `Nonaktifkan ${email}? Pengguna ini tidak akan bisa masuk lagi.` : `Aktifkan kembali ${email}?`)) return;
  try {
    await api(`/rest/v1/app_users?email=eq.${encodeURIComponent(email)}`, { method: 'PATCH', headers: { Prefer: 'return=minimal' }, body: { active: !active } });
    await loadData();
  } catch (error) { showToast(error.message); }
}

async function submitPromo(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  const body = {
    code: String(form.get('code')).trim().toUpperCase(),
    name: String(form.get('name')).trim(),
    kind: form.get('kind'),
    value: Number(form.get('value')),
    min_duration_minutes: Number(form.get('min_duration_minutes') || 0),
    valid_from: localDate(),
    valid_until: form.get('valid_until') || null,
  };
  if (body.kind === 'percent' && body.value > 100) { showToast('Persentase maksimal 100.'); return; }
  try {
    await api('/rest/v1/discount_rules', { method: 'POST', headers: { Prefer: 'return=minimal' }, body });
    formElement.reset();
    await loadData();
    showToast('Promo disimpan');
  } catch (error) {
    showToast(/duplicate|discount_rules_code_key/i.test(error.message) ? 'Kode promo sudah dipakai.' : error.message);
  }
}

async function toggleRule(id, active) {
  try {
    await api(`/rest/v1/discount_rules?id=eq.${encodeURIComponent(id)}`, { method: 'PATCH', headers: { Prefer: 'return=minimal' }, body: { active: !active } });
    await loadData();
  } catch (error) { showToast(error.message); }
}

async function submitRate(event) {
  event.preventDefault();
  const formElement = event.target.closest('form');
  const rate = Number(new FormData(formElement).get('rate'));
  if (!(rate > 0)) return;
  if (!confirm(`Ubah tarif menjadi ${money(rate)} per jam? Berlaku untuk transaksi baru.`)) return;
  try {
    await api(`/rest/v1/studio_rooms?id=eq.${encodeURIComponent(formElement.dataset.room)}`, { method: 'PATCH', headers: { Prefer: 'return=minimal' }, body: { hourly_rate: rate } });
    await loadData();
    showToast('Tarif ruang diperbarui');
  } catch (error) { showToast(error.message); }
}

// ---------------- Akuntansi & laporan (owner) ----------------

function renderJournals() {
  $('#journals-body').innerHTML = state.journals.map((journal) => {
    const debit = sum(journal.lines, (line) => line.debit);
    const credit = sum(journal.lines, (line) => line.credit);
    const detail = journal.lines.map((line) => {
      const name = line.account ? `${line.account.code} ${line.account.name}` : line.account_id;
      return Number(line.debit) > 0
        ? `<span>D ${escapeHtml(name)}: ${money(line.debit)}</span>`
        : `<span class="credit-line">K ${escapeHtml(name)}: ${money(line.credit)}</span>`;
    }).join('');
    return `<tr>
        <td>${escapeHtml(journal.journal_number)}</td>
        <td>${escapeHtml(journal.journal_date)}</td>
        <td>${escapeHtml(journal.description)}<small class="journal-lines">${detail}</small></td>
        <td class="numeric">${money(debit)}</td>
        <td class="numeric">${money(credit)}</td>
      </tr>`;
  }).join('') || '<tr><td colspan="5"><div class="empty-state"><strong>Belum ada jurnal</strong></div></td></tr>';
}


function journalEntries() {
  return state.journals
    .flatMap((journal) => journal.lines.map((line) => ({ ...line, journal })))
    .sort((a, b) => (a.journal.journal_date + a.journal.journal_number).localeCompare(b.journal.journal_date + b.journal.journal_number));
}


const accountById = (id) => state.accounts.find((account) => account.id === id);

const signedBalance = (account, debit, credit) => (account?.normal_balance === 'credit' ? credit - debit : debit - credit);


function renderLedger() {
  const select = $('#ledger-account');
  const used = new Set(state.journals.flatMap((journal) => journal.lines.map((line) => line.account_id)));
  const previous = select.value;
  select.innerHTML = state.accounts.map((account) => `<option value="${account.id}">${escapeHtml(account.code)} ${escapeHtml(account.name)}${used.has(account.id) ? '' : ' (belum ada mutasi)'}</option>`).join('');
  select.value = previous && state.accounts.some((a) => a.id === previous) ? previous : (state.accounts.find((a) => used.has(a.id))?.id || state.accounts[0]?.id || '');
  const account = accountById(select.value);
  if (!account) {
    $('#ledger-summary').innerHTML = '';
    $('#ledger-body').innerHTML = '<tr><td colspan="6"><div class="empty-state"><strong>Belum ada akun</strong></div></td></tr>';
    return;
  }
  const start = $('#ledger-start').value;
  const end = $('#ledger-end').value;
  const entries = journalEntries().filter((entry) => entry.account_id === account.id);
  let balance = 0;
  let opening = 0;
  const rows = [];
  for (const entry of entries) {
    const date = entry.journal.journal_date;
    const change = signedBalance(account, Number(entry.debit), Number(entry.credit));
    if (start && date < start) { opening += change; balance += change; continue; }
    if (end && date > end) continue;
    balance += change;
    rows.push({ entry, balance });
  }
  const debit = sum(rows, (row) => row.entry.debit);
  const credit = sum(rows, (row) => row.entry.credit);
  $('#ledger-summary').innerHTML = `
    <div><span>Saldo awal</span><strong>${money(opening)}</strong></div>
    <div><span>Total debit</span><strong>${money(debit)}</strong></div>
    <div><span>Total kredit</span><strong>${money(credit)}</strong></div>
    <div class="highlight"><span>Saldo akhir (${account.normal_balance === 'credit' ? 'kredit' : 'debit'})</span><strong>${money(balance)}</strong></div>`;
  $('#ledger-body').innerHTML = (start && opening ? `<tr class="opening"><td>${escapeHtml(start)}</td><td></td><td>Saldo awal</td><td></td><td></td><td class="numeric">${money(opening)}</td></tr>` : '')
    + (rows.map(({ entry, balance: running }) => `<tr>
        <td>${escapeHtml(entry.journal.journal_date)}</td>
        <td>${escapeHtml(entry.journal.journal_number)}</td>
        <td>${escapeHtml(entry.journal.description)}${entry.memo ? `<small>${escapeHtml(entry.memo)}</small>` : ''}</td>
        <td class="numeric">${Number(entry.debit) ? money(entry.debit) : ''}</td>
        <td class="numeric">${Number(entry.credit) ? money(entry.credit) : ''}</td>
        <td class="numeric"><strong>${money(running)}</strong></td>
      </tr>`).join('') || '<tr><td colspan="6"><div class="empty-state"><strong>Belum ada mutasi</strong><span>Akun ini belum dipakai pada periode yang dipilih.</span></div></td></tr>');
}


function renderTrialBalance() {
  const asOf = $('#trialbalance-date').value;
  const totals = new Map();
  for (const entry of journalEntries()) {
    if (asOf && entry.journal.journal_date > asOf) continue;
    const item = totals.get(entry.account_id) || { debit: 0, credit: 0 };
    item.debit += Number(entry.debit);
    item.credit += Number(entry.credit);
    totals.set(entry.account_id, item);
  }
  let totalDebit = 0;
  let totalCredit = 0;
  const rows = state.accounts.filter((account) => totals.has(account.id)).map((account) => {
    const { debit, credit } = totals.get(account.id);
    const net = debit - credit;
    const debitSide = net > 0 ? net : 0;
    const creditSide = net < 0 ? -net : 0;
    totalDebit += debitSide;
    totalCredit += creditSide;
    return `<tr>
        <td><span class="code">${escapeHtml(account.code)}</span></td>
        <td>${escapeHtml(account.name)}</td>
        <td><small>${ACCOUNT_TYPES[account.type] || escapeHtml(account.type)}</small></td>
        <td class="numeric">${debitSide ? money(debitSide) : '-'}</td>
        <td class="numeric">${creditSide ? money(creditSide) : '-'}</td>
      </tr>`;
  });
  $('#trialbalance-body').innerHTML = rows.join('') || '<tr><td colspan="5"><div class="empty-state"><strong>Belum ada jurnal</strong><span>Neraca saldo terisi setelah ada pembayaran atau jasa yang selesai.</span></div></td></tr>';
  const balanced = Math.abs(totalDebit - totalCredit) < 0.005;
  $('#trialbalance-foot').innerHTML = rows.length ? `<tr><td colspan="3">Total</td><td class="numeric">${money(totalDebit)}</td><td class="numeric">${money(totalCredit)}</td></tr>` : '';
  const badge = $('#trialbalance-badge');
  badge.hidden = !rows.length;
  badge.className = `balance-badge ${balanced ? 'ok' : 'bad'}`;
  badge.textContent = balanced ? 'Seimbang' : `Selisih ${money(Math.abs(totalDebit - totalCredit))}`;
}


function renderReport() {
  const start = $('#report-start').value;
  const end = $('#report-end').value;
  const inRange = (date) => date && (!start || date >= start) && (!end || date <= end);
  const byCode = new Map();
  for (const entry of journalEntries()) {
    if (!inRange(entry.journal.journal_date)) continue;
    const code = entry.account?.code || accountById(entry.account_id)?.code;
    const item = byCode.get(code) || { debit: 0, credit: 0 };
    item.debit += Number(entry.debit);
    item.credit += Number(entry.credit);
    byCode.set(code, item);
  }
  const credit = (code) => (byCode.get(code)?.credit || 0) - (byCode.get(code)?.debit || 0);
  const debit = (code) => (byCode.get(code)?.debit || 0) - (byCode.get(code)?.credit || 0);
  const rental = credit('4001');
  const service = credit('4101') + credit('4102');
  const discount = debit('4201');
  const netSales = rental + service - discount;
  const forfeit = credit('4901');
  const totalRevenue = netSales + forfeit;
  const outputTax = credit('2102');
  const mdr = debit('5201');
  const received = sum(state.payments.filter((payment) => inRange(payment.payment_date)), (payment) => payment.amount);
  const refunded = sum(state.journals.filter((journal) => journal.source_event === 'cancel_refund' && inRange(journal.journal_date))
    .flatMap((journal) => journal.lines), (line) => line.credit) ;
  const receivable = sum(state.transactions.filter(isAccountsReceivable), (item) => item.receivable_amount);
  const finalTax = Math.round(totalRevenue * 0.005);
  const label = start || end ? `${start || 'awal'} s.d. ${end || 'sekarang'}` : 'Semua periode';
  const row = (name, value, cls = '') => `<tr class="${cls}"><td>${name}</td><td class="numeric">${money(value)}</td></tr>`;

  $('#report-content').innerHTML = `<div class="panel-heading"><h2>Ringkasan periode</h2><span class="period">${escapeHtml(label)}</span></div>
    <div class="stats">
      <article><span>Pendapatan bersih</span><strong>${money(totalRevenue)}</strong></article>
      <article><span>Pembayaran diterima</span><strong>${money(received)}</strong></article>
      <article><span>Piutang usaha per hari ini</span><strong>${money(receivable)}</strong></article>
    </div>
    <div class="report-grid">
      <table class="statement">
        <caption>Pendapatan (diakui saat sesi selesai)</caption>
        <tbody>
          ${row('Pendapatan sewa studio (4001)', rental)}
          ${service ? row('Pendapatan jasa lain (4101/4102)', service) : ''}
          ${row('Dikurangi: diskon penjualan (4201)', -discount)}
          ${row('Pendapatan usaha bersih', netSales, 'subtotal')}
          ${row('Pendapatan pembatalan / uang muka hangus (4901)', forfeit)}
          ${row('Total pendapatan', totalRevenue, 'total')}
        </tbody>
      </table>
      <table class="statement">
        <caption>Kas, pajak, dan biaya</caption>
        <tbody>
          ${row('Pembayaran diterima dari pelanggan', received)}
          ${row('Refund ke pelanggan', -refunded)}
          ${row('Biaya MDR / administrasi bank (5201)', -mdr)}
          ${row('PPN keluaran tercatat (2102)', outputTax)}
          ${Number(state.settings.tax_rate) > 0 ? '' : row('Estimasi PPh Final UMKM 0,5% x total pendapatan', finalTax, 'muted')}
        </tbody>
      </table>
    </div>
    <p class="report-note">Angka pendapatan diambil dari jurnal pada rentang tanggal jurnal, sehingga sama dengan Buku Besar dan Neraca Saldo. Status pajak usaha (PKP atau bukan PKP) diatur di Master Data &gt; Pengaturan pajak; estimasi PPh Final 0,5% hanya ditampilkan untuk usaha bukan PKP.</p>`;
}


function renderSettings() {
  const mode = Number(state.settings.tax_rate) > 0 ? 'pkp' : 'umkm';
  const input = $(`#settings-form input[value="${mode}"]`);
  if (input && !$('#settings-form').contains(document.activeElement)) input.checked = true;
}


async function submitSettings(event) {
  event.preventDefault();
  const mode = new FormData(event.currentTarget).get('tax_mode');
  const body = mode === 'pkp'
    ? { tax_rate: 0.11, tax_label: 'PPN 11% (12% x DPP 11/12)', updated_at: new Date().toISOString() }
    : { tax_rate: 0, tax_label: 'Tanpa PPN (bukan PKP)', updated_at: new Date().toISOString() };
  try {
    await api('/rest/v1/app_settings?id=eq.true', { method: 'PATCH', headers: { Prefer: 'return=minimal' }, body });
    await loadData();
    showToast('Pengaturan pajak disimpan');
  } catch (error) {
    showToast(error.message);
  }
}


// ---------------- Invoice, kuitansi, dan WhatsApp ----------------
// Dokumen sumber: invoice (dasar tagihan/piutang) per transaksi dan kuitansi (bukti kas masuk)
// per pembayaran. Isinya diambil dari data yang sudah dikunci database, jadi tidak dapat diedit
// terpisah dari pembukuan.

const invoiceNumber = (transaction) => String(transaction.transaction_number || '').replace(/^TRX-/, 'INV-');
const longDate = new Intl.DateTimeFormat('id-ID', { timeZone: 'Asia/Jakarta', day: 'numeric', month: 'long', year: 'numeric' });
const formatDateOnly = (value) => (value ? longDate.format(new Date(`${value}T00:00:00${BUSINESS_TZ_OFFSET}`)) : '-');

function terbilang(value) {
  const words = ['', 'satu', 'dua', 'tiga', 'empat', 'lima', 'enam', 'tujuh', 'delapan', 'sembilan', 'sepuluh', 'sebelas'];
  const say = (n) => {
    if (n < 12) return words[n];
    if (n < 20) return `${say(n - 10)} belas`;
    if (n < 100) return `${say(Math.floor(n / 10))} puluh${n % 10 ? ` ${say(n % 10)}` : ''}`;
    if (n < 200) return `seratus${n > 100 ? ` ${say(n - 100)}` : ''}`;
    if (n < 1000) return `${say(Math.floor(n / 100))} ratus${n % 100 ? ` ${say(n % 100)}` : ''}`;
    if (n < 2000) return `seribu${n > 1000 ? ` ${say(n - 1000)}` : ''}`;
    if (n < 1e6) return `${say(Math.floor(n / 1000))} ribu${n % 1000 ? ` ${say(n % 1000)}` : ''}`;
    if (n < 1e9) return `${say(Math.floor(n / 1e6))} juta${n % 1e6 ? ` ${say(n % 1e6)}` : ''}`;
    if (n < 1e12) return `${say(Math.floor(n / 1e9))} miliar${n % 1e9 ? ` ${say(n % 1e9)}` : ''}`;
    return `${say(Math.floor(n / 1e12))} triliun${n % 1e12 ? ` ${say(n % 1e12)}` : ''}`;
  };
  const amount = Math.round(Number(value || 0) * 100);
  const rupiah = Math.floor(amount / 100);
  const sen = amount % 100;
  const text = `${rupiah === 0 ? 'nol' : say(rupiah)} rupiah${sen ? ` ${say(sen)} sen` : ''}`;
  return text.charAt(0).toUpperCase() + text.slice(1);
}

function invoiceStatus(transaction) {
  if (isCancelled(transaction)) return { label: 'Dibatalkan', key: 'void' };
  if (transaction.payment_status === 'Lunas') return { label: 'Lunas', key: 'paid' };
  const overdue = transaction.event_start ? new Date(transaction.event_start) <= new Date() : transaction.event_date <= localDate();
  if (Number(transaction.paid_amount) > 0) return { label: overdue ? 'Jatuh tempo' : 'DP diterima', key: overdue ? 'due' : 'partial' };
  return { label: overdue ? 'Jatuh tempo' : 'Belum dibayar', key: overdue ? 'due' : 'open' };
}

const dpMinimum = (transaction) => Math.ceil(Number(transaction.total_amount) * Number(state.settings.dp_percent ?? 50) / 100);
const paymentsOf = (transactionId) => state.payments.filter((payment) => payment.transaction_id === transactionId)
  .sort((a, b) => String(a.payment_date + a.created_at).localeCompare(String(b.payment_date + b.created_at)));
const customerOf = (transaction) => state.customers.find((customer) => customer.id === transaction.customer_id) || transaction.customer || {};

function documentHeader(title, number, meta, stamp = '') {
  const s = state.settings;
  return `<header class="doc-header">
      <div class="doc-brand">
        <img src="assets/logo.svg" alt="" width="52" height="52">
        <div><strong>${escapeHtml(s.business_name || 'Kilas Studio')}</strong>
          <span>${escapeHtml(s.business_address || '')}</span>
          <span>${escapeHtml([s.business_phone, s.business_email].filter(Boolean).join(' | '))}</span>
          ${s.npwp ? `<span>NPWP ${escapeHtml(s.npwp)}</span>` : ''}</div>
      </div>
      <div class="doc-title"><h1>${title}</h1><b>${escapeHtml(number)}</b>${meta}${stamp}</div>
    </header>`;
}

function renderInvoice(transaction) {
  const s = state.settings;
  const customer = customerOf(transaction);
  const status = invoiceStatus(transaction);
  const hours = Number(transaction.duration_minutes) / 60;
  const rate = hours ? Number(transaction.package_price) / hours : 0;
  const payments = paymentsOf(transaction.id);
  const received = payments.filter((payment) => payment.status === 'received');
  const dp = dpMinimum(transaction);
  const dpShort = Math.max(0, dp - Number(transaction.paid_amount));
  const showDp = !isCancelled(transaction) && transaction.service_status === 'Menunggu Pelaksanaan' && dpShort > 0 && Number(s.dp_percent) > 0;

  return `${documentHeader('Invoice', invoiceNumber(transaction), `
      <dl><dt>Tanggal terbit</dt><dd>${formatDateOnly(transaction.transaction_date)}</dd>
      <dt>Jatuh tempo</dt><dd>${transaction.event_start ? `${formatDateOnly(transaction.event_date)}, ${timeFormat.format(new Date(transaction.event_start))} WIB` : formatDateOnly(transaction.event_date)}</dd>
      <dt>No. transaksi</dt><dd>${escapeHtml(transaction.transaction_number)}</dd></dl>`, `<div class="doc-stamp ${status.key}">${status.label}</div>`)}
    <section class="doc-parties">
      <div><span class="doc-label">Ditagihkan kepada</span><strong>${escapeHtml(customer.full_name || '-')}</strong>
        <span>${escapeHtml(customer.phone || '')}</span>${customer.address ? `<span>${escapeHtml(customer.address)}</span>` : ''}</div>
      <div><span class="doc-label">Detail sesi</span><strong>${escapeHtml(transaction.package?.name || '-')}</strong>
        <span>${escapeHtml(sessionLabel(transaction))}</span><span>${escapeHtml(transaction.event_type || '')}</span></div>
    </section>
    <table class="doc-items">
      <thead><tr><th>Deskripsi</th><th class="num">Durasi</th><th class="num">Tarif per jam</th><th class="num">Jumlah</th></tr></thead>
      <tbody>
        <tr><td><strong>Sewa ${escapeHtml(transaction.package?.name || 'ruang studio')}</strong><small>${escapeHtml(transaction.event_type || '')}</small></td>
          <td class="num">${hours.toLocaleString('id-ID')} jam</td><td class="num">${money(rate)}</td><td class="num">${money(transaction.package_price)}</td></tr>
        ${Number(transaction.discount_amount) > 0 ? `<tr><td>${escapeHtml(transaction.discount_label || 'Diskon')}</td><td></td><td></td><td class="num">- ${money(transaction.discount_amount)}</td></tr>` : ''}
      </tbody>
    </table>
    <div class="doc-summary">
      <div class="doc-terbilang"><span class="doc-label">Terbilang</span><em>${terbilang(transaction.total_amount)}</em></div>
      <table>
        <tr><td>Subtotal</td><td class="num">${money(Number(transaction.package_price) - Number(transaction.discount_amount))}</td></tr>
        ${Number(transaction.tax_amount) > 0 ? `<tr><td>${escapeHtml(s.tax_label || 'PPN')}</td><td class="num">${money(transaction.tax_amount)}</td></tr>` : ''}
        <tr class="grand"><td>Total tagihan</td><td class="num">${money(transaction.total_amount)}</td></tr>
        ${received.map((payment) => `<tr class="paid"><td>${escapeHtml(payment.payment_number)}, ${formatDateOnly(payment.payment_date)} (${escapeHtml(METHOD_LABELS[payment.method] || payment.method)})</td><td class="num">- ${money(payment.amount)}</td></tr>`).join('')}
        <tr class="due"><td>${isCancelled(transaction) ? 'Sisa tagihan (dibatalkan)' : 'Sisa tagihan'}</td><td class="num">${money(isCancelled(transaction) ? 0 : transaction.receivable_amount)}</td></tr>
      </table>
    </div>
    ${showDp ? `<p class="doc-callout">DP minimal ${Number(s.dp_percent)}% sebesar <b>${money(dp)}</b> untuk mengunci jadwal${Number(transaction.paid_amount) > 0 ? `; kurang <b>${money(dpShort)}</b>` : ''}.</p>` : ''}
    ${isCancelled(transaction) ? `<p class="doc-callout void">Transaksi dibatalkan: ${escapeHtml(transaction.cancellation_reason || '-')}.${payments.some((p) => p.status === 'refunded') ? ` Pembayaran ${money(sum(payments.filter((p) => p.status === 'refunded'), (p) => p.amount))} telah dikembalikan.` : Number(transaction.paid_amount) > 0 ? ' Uang muka hangus sesuai kebijakan pembatalan.' : ''}</p>` : ''}
    <section class="doc-footer-grid">
      <div><span class="doc-label">Cara pembayaran</span>
        <p>Transfer ke <b>${escapeHtml(s.bank_name || '')} ${escapeHtml(s.bank_account_no || '')}</b> a.n. ${escapeHtml(s.bank_account_name || '')}.</p>
        ${s.qris_note ? `<p>${escapeHtml(s.qris_note)}</p>` : ''}
        <p>Cantumkan nomor <b>${escapeHtml(invoiceNumber(transaction))}</b> pada keterangan transfer.</p></div>
      <div><span class="doc-label">Ketentuan</span><p>${escapeHtml(s.payment_terms || '')}</p><p>${escapeHtml(s.cancel_policy || '')}</p></div>
    </section>
    <footer class="doc-foot">
      <span>Dibuat oleh ${escapeHtml(userName(transaction.recorded_by))}. Dicetak ${dateTimeFormat.format(new Date())} WIB oleh ${escapeHtml(userName(myEmail()))}.</span>
      <span>Dokumen dibuat oleh sistem dan sah tanpa tanda tangan.${Number(transaction.tax_amount) > 0 ? ' Invoice ini bukan Faktur Pajak.' : ''}</span>
    </footer>`;
}

function renderReceipt(payment) {
  const s = state.settings;
  const transaction = state.transactions.find((item) => item.id === payment.transaction_id) || {};
  const customer = customerOf(transaction);
  const received = paymentsOf(transaction.id).filter((item) => item.status === 'received' || item.id === payment.id);
  const cumulative = sum(received.slice(0, received.findIndex((item) => item.id === payment.id) + 1), (item) => item.amount);
  const remaining = Math.max(0, Number(transaction.total_amount) - cumulative);
  const purpose = remaining <= 0 ? 'Pelunasan' : cumulative === Number(payment.amount) ? 'Uang muka (DP)' : 'Pembayaran sebagian';
  const refunded = payment.status === 'refunded';

  return `${documentHeader('Kuitansi', payment.payment_number, `
      <dl><dt>Tanggal</dt><dd>${formatDateOnly(payment.payment_date)}</dd><dt>Untuk invoice</dt><dd>${escapeHtml(invoiceNumber(transaction))}</dd></dl>`,
    refunded ? '<div class="doc-stamp void">Dikembalikan</div>' : '<div class="doc-stamp paid">Diterima</div>')}
    <section class="receipt-body">
      <div class="receipt-row"><span>Telah terima dari</span><strong>${escapeHtml(customer.full_name || '-')}</strong></div>
      <div class="receipt-row"><span>Uang sejumlah</span><em>${terbilang(payment.amount)}</em></div>
      <div class="receipt-row"><span>Untuk pembayaran</span><strong>${purpose} sewa ${escapeHtml(transaction.package?.name || 'ruang studio')}, sesi ${escapeHtml(sessionLabel(transaction))}</strong></div>
      <div class="receipt-row"><span>Metode</span><strong>${escapeHtml(METHOD_LABELS[payment.method] || payment.method)}${payment.notes ? `, ${escapeHtml(payment.notes)}` : ''}</strong></div>
    </section>
    <div class="receipt-bottom">
      <div class="receipt-amount"><span class="doc-label">Jumlah</span><b>${money(payment.amount)}</b></div>
      <table>
        <tr><td>Total tagihan</td><td class="num">${money(transaction.total_amount)}</td></tr>
        <tr><td>Total dibayar s.d. kuitansi ini</td><td class="num">${money(cumulative)}</td></tr>
        <tr class="due"><td>Sisa tagihan</td><td class="num">${money(remaining)}</td></tr>
      </table>
      <div class="receipt-sign"><span>${escapeHtml(s.business_city || '')}, ${formatDateOnly(payment.payment_date)}</span><span>Diterima oleh,</span><strong>${escapeHtml(userName(payment.recorded_by))}</strong><small>${escapeHtml(s.business_name || 'Kilas Studio')}</small></div>
    </div>
    ${refunded ? `<p class="doc-callout void">Pembayaran ini telah dikembalikan kepada pelanggan karena transaksi dibatalkan.</p>` : ''}
    <footer class="doc-foot"><span>Dicetak ${dateTimeFormat.format(new Date())} WIB oleh ${escapeHtml(userName(myEmail()))}.</span><span>Kuitansi dibuat oleh sistem dan sah tanpa tanda tangan basah.</span></footer>`;
}

function whatsappNumber(phone) {
  let digits = String(phone || '').replace(/\D/g, '');
  if (digits.startsWith('0')) digits = `62${digits.slice(1)}`;
  else if (digits.startsWith('8')) digits = `62${digits}`;
  return /^62\d{8,13}$/.test(digits) ? digits : null;
}

function invoiceMessage(transaction) {
  const s = state.settings;
  const customer = customerOf(transaction);
  const lines = [
    `Halo ${customer.full_name || 'Kak'},`,
    '',
    `Berikut tagihan ${s.business_name || 'Kilas Studio'}:`,
    `Invoice: ${invoiceNumber(transaction)}`,
    `Sesi: ${transaction.package?.name || '-'}, ${sessionLabel(transaction)}`,
    `Total tagihan: ${money(transaction.total_amount)}`,
    `Sudah dibayar: ${money(transaction.paid_amount)}`,
    `Sisa tagihan: ${money(transaction.receivable_amount)}`,
  ];
  if (transaction.service_status === 'Menunggu Pelaksanaan' && Number(transaction.paid_amount) < dpMinimum(transaction) && Number(s.dp_percent) > 0) {
    lines.push(`DP minimal ${Number(s.dp_percent)}%: ${money(dpMinimum(transaction))}`);
  }
  lines.push('', `Pembayaran dapat ditransfer ke ${s.bank_name} ${s.bank_account_no} a.n. ${s.bank_account_name}, mohon cantumkan nomor ${invoiceNumber(transaction)} pada keterangan.`);
  if (s.qris_note) lines.push(s.qris_note);
  lines.push('', 'Terima kasih.', s.business_name || 'Kilas Studio');
  return lines.join('\n');
}

function receiptMessage(payment) {
  const s = state.settings;
  const transaction = state.transactions.find((item) => item.id === payment.transaction_id) || {};
  const customer = customerOf(transaction);
  const remaining = Number(transaction.receivable_amount || 0);
  return [
    `Halo ${customer.full_name || 'Kak'},`,
    '',
    `Pembayaran ${money(payment.amount)} via ${METHOD_LABELS[payment.method] || payment.method} untuk ${invoiceNumber(transaction)} sudah kami terima (kuitansi ${payment.payment_number}).`,
    remaining > 0 ? `Sisa tagihan saat ini: ${money(remaining)}.` : 'Tagihan Anda sudah lunas.',
    `Sesi: ${transaction.package?.name || '-'}, ${sessionLabel(transaction)}`,
    '',
    'Terima kasih.',
    s.business_name || 'Kilas Studio',
  ].join('\n');
}

let currentDocument = null;
function openDocument(kind, id) {
  if (kind === 'invoice') {
    const transaction = state.transactions.find((item) => item.id === id);
    if (!transaction) return;
    currentDocument = { kind, id, phone: customerOf(transaction).phone, message: invoiceMessage(transaction), title: invoiceNumber(transaction) };
    $('#document-title').textContent = `Invoice ${invoiceNumber(transaction)}`;
    $('#document-subtitle').textContent = `${customerOf(transaction).full_name || '-'}, ${invoiceStatus(transaction).label.toLowerCase()}`;
    $('#document-paper').innerHTML = renderInvoice(transaction);
  } else {
    const payment = state.payments.find((item) => item.id === id);
    if (!payment) return;
    const transaction = state.transactions.find((item) => item.id === payment.transaction_id) || {};
    currentDocument = { kind, id, phone: customerOf(transaction).phone, message: receiptMessage(payment), title: payment.payment_number };
    $('#document-title').textContent = `Kuitansi ${payment.payment_number}`;
    $('#document-subtitle').textContent = `${customerOf(transaction).full_name || '-'}, ${money(payment.amount)}`;
    $('#document-paper').innerHTML = renderReceipt(payment);
  }
  $('#document-whatsapp').disabled = !whatsappNumber(currentDocument.phone);
  $('#document-whatsapp').title = whatsappNumber(currentDocument.phone) ? '' : 'Nomor telepon pelanggan tidak valid untuk WhatsApp';
  closeDialogs();
  $('#document-dialog').showModal();
  if (window.lucide) window.lucide.createIcons();
}

function printDocument() {
  if (!currentDocument) return;
  const root = $('#print-root');
  root.innerHTML = `<div class="paper">${$('#document-paper').innerHTML}</div>`;
  const previousTitle = document.title;
  document.title = currentDocument.title; // menjadi nama file saat "Simpan sebagai PDF"
  document.body.classList.add('print-mode');
  const cleanup = () => {
    document.body.classList.remove('print-mode');
    root.innerHTML = '';
    document.title = previousTitle;
    window.removeEventListener('afterprint', cleanup);
  };
  window.addEventListener('afterprint', cleanup);
  window.print();
}

function sendWhatsApp() {
  if (!currentDocument) return;
  const number = whatsappNumber(currentDocument.phone);
  if (!number) { showToast('Nomor telepon pelanggan tidak valid untuk WhatsApp.'); return; }
  window.open(`https://wa.me/${number}?text=${encodeURIComponent(currentDocument.message)}`, '_blank', 'noopener');
}

const PROFILE_FIELDS = ['business_name', 'business_city', 'business_address', 'business_phone', 'business_email', 'npwp',
  'bank_name', 'bank_account_no', 'bank_account_name', 'dp_percent', 'qris_note', 'payment_terms', 'cancel_policy'];

function renderProfileForm() {
  const form = $('#profile-form');
  if (form.contains(document.activeElement)) return;
  PROFILE_FIELDS.forEach((field) => { form.elements[field].value = state.settings[field] ?? ''; });
}

async function submitProfile(event) {
  event.preventDefault();
  const form = new FormData(event.currentTarget);
  const body = Object.fromEntries(PROFILE_FIELDS.map((field) => [field, String(form.get(field) ?? '').trim()]));
  body.dp_percent = Number(body.dp_percent);
  body.npwp = body.npwp || null;
  body.updated_at = new Date().toISOString();
  try {
    await api('/rest/v1/app_settings?id=eq.true', { method: 'PATCH', headers: { Prefer: 'return=minimal' }, body });
    await loadData();
    showToast('Profil usaha disimpan');
  } catch (error) { showToast(error.message); }
}

// ---------------- Navigasi ----------------

const VIEW_TITLES = {
  dashboard: ['RINGKASAN', 'Selamat datang kembali', '', 'Dashboard'],
  masters: ['MASTER DATA', 'Data pelanggan, ruang, dan promo', 'Kelola pelanggan; tarif, promo, dan pajak ditetapkan owner.', 'Master Data'],
  transactions: ['TRANSAKSI PENDAPATAN', 'Transaksi sewa ruang', 'Catat sesi sewa ruang, jadwal, dan tagihannya.', 'Transaksi Pendapatan'],
  payments: ['PEMBAYARAN', 'Riwayat penerimaan kas', 'DP, pembayaran sebagian, pelunasan, dan refund.', 'Pembayaran'],
  receivables: ['PIUTANG USAHA', 'Piutang dan tagihan', 'Piutang usaha berasal dari sesi yang sudah selesai; tagihan sesi terjadwal belum termasuk piutang.', 'Piutang'],
  journals: ['AKUNTANSI', 'Jurnal umum', 'Jurnal terbentuk otomatis dari pembayaran, penyelesaian sesi, dan pembatalan.', 'Jurnal Umum'],
  ledger: ['AKUNTANSI', 'Buku besar', 'Mutasi dan saldo berjalan untuk setiap akun.', 'Buku Besar'],
  trialbalance: ['AKUNTANSI', 'Neraca saldo', 'Saldo akhir seluruh akun; total debit dan kredit harus sama.', 'Neraca Saldo'],
  reports: ['PENGAWASAN', 'Laporan pendapatan', 'Lihat pendapatan dan penerimaan per periode.', 'Laporan'],
  approvals: ['PENGAWASAN', 'Persetujuan', 'Putuskan pengajuan pembatalan dan koreksi dari admin.', 'Persetujuan'],
  users: ['PENGAWASAN', 'Pengguna', 'Kelola admin yang dapat masuk ke aplikasi.', 'Pengguna'],
};

function greeting() {
  const hour = new Date().getHours();
  const part = hour < 11 ? 'pagi' : hour < 15 ? 'siang' : hour < 18 ? 'sore' : 'malam';
  const name = (state.me?.full_name || myEmail().split('@')[0] || '').split(/[\s._-]/)[0];
  return `Selamat ${part}${name ? `, ${name.charAt(0).toUpperCase()}${name.slice(1)}` : ''}`;
}

function setSidebar(open) {
  $('#sidebar').classList.toggle('open', open);
  $('#sidebar-overlay').hidden = !open;
}

function showView(name) {
  if (!VIEW_TITLES[name] || (OWNER_VIEWS.includes(name) && !isOwner())) name = 'dashboard';
  $$('.view').forEach((view) => { view.hidden = view.id !== `${name}-view`; });
  $$('.nav').forEach((link) => link.classList.toggle('active', link.dataset.view === name));
  const [eyebrow, title, description, crumb] = VIEW_TITLES[name];
  $('#page-eyebrow').textContent = name === 'dashboard' ? (isOwner() ? 'RINGKASAN BISNIS' : 'PEKERJAAN HARI INI') : eyebrow;
  $('#page-title').textContent = name === 'dashboard' ? greeting() : title;
  $('#page-description').textContent = name === 'dashboard'
    ? (isOwner() ? 'Posisi pendapatan, kas, piutang, dan hal yang perlu Anda putuskan.' : 'Jadwal ruang hari ini, sesi yang perlu ditandai selesai, dan rekap kas Anda.')
    : description;
  $('#topbar-page').textContent = crumb;
  $('#new-transaction-button').hidden = !['dashboard', 'transactions'].includes(name);
  setSidebar(false);
}

function showMasterTab(name) {
  const tab = $(`[data-master-tab="${name}"]`);
  if (!tab || tab.hidden) name = 'customers';
  $$('[data-master-tab]').forEach((item) => { item.classList.toggle('active', item.dataset.masterTab === name); item.setAttribute('aria-selected', item.dataset.masterTab === name); });
  ['customers', 'packages', 'promos', 'addons', 'accounts', 'settings', 'profile'].forEach((key) => { $(`#master-${key}`).hidden = key !== name; });
}

// ---------------- Transaksi & pembayaran ----------------

async function submitCustomer(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  const body = { full_name: String(form.get('full_name')).trim(), phone: String(form.get('phone')).trim(), address: String(form.get('address') || '').trim() };
  if (body.full_name.length < 2) throw new Error('Nama pelanggan minimal 2 karakter');
  await api('/rest/v1/customers', { method: 'POST', headers: { Prefer: 'return=minimal' }, body });
  formElement.reset();
  await loadData();
  showToast('Pelanggan berhasil ditambahkan');
}

// Pratinjau harga; nilai final dihitung ulang database (tarif x durasi, promo, pajak).
function calculateTotals() {
  const form = $('#transaction-form');
  const option = form.elements.package_id.selectedOptions[0];
  const rate = Number(option?.dataset.price || 0);
  const minutes = Math.max(0, Number(form.elements.duration_minutes.value || 0));
  const price = roundMoney(rate * minutes / 60);
  const rule = state.rules.find((item) => item.id === form.elements.discount_rule_id.value);
  let discount = 0;
  let hint = '';
  if (rule) {
    if (minutes < rule.min_duration_minutes) hint = `Promo ini hanya untuk sesi minimal ${rule.min_duration_minutes} menit.`;
    else discount = Math.min(price, rule.kind === 'percent' ? Math.round(price * Number(rule.value) / 100) : Number(rule.value));
  } else if (isOwner()) {
    discount = Math.max(0, Number(form.elements.discount.value || 0));
  }
  const subtotal = Math.max(0, price - discount);
  const tax = roundMoney(subtotal * Number(state.settings.tax_rate || 0));
  return { rate, minutes, price, rule, discount, hint, subtotal, tax, total: roundMoney(subtotal + tax) };
}

function updateTransactionTotal() {
  const { rate, minutes, price, rule, discount, hint, subtotal, tax, total } = calculateTotals();
  $('#transaction-base-label').textContent = `Sewa ruang (${(minutes / 60).toLocaleString('id-ID')} jam x ${money(rate)})`;
  $('#transaction-base').textContent = money(price);
  $('#transaction-discount-label').textContent = rule ? `Promo ${rule.code}` : 'Diskon';
  $('#transaction-discount').textContent = discount ? `- ${money(discount)}` : money(0);
  $('#transaction-subtotal').textContent = money(subtotal);
  $('#transaction-tax').textContent = money(tax);
  $('#transaction-tax-label').textContent = state.settings.tax_rate > 0 ? state.settings.tax_label : 'Pajak (usaha tidak memungut PPN)';
  $('#transaction-total').textContent = money(total);
  $('#promo-hint').textContent = hint;
  const manual = $('#transaction-form [name="discount"]');
  manual.disabled = Boolean(rule);
  if (rule) manual.value = 0;
}

function openTransactionDialog() {
  if (!state.customers.length) {
    showToast('Tambahkan pelanggan terlebih dahulu di menu Master Data.');
    showView('masters');
    return;
  }
  if (!state.packages.length) { showToast('Belum ada ruang aktif.'); return; }
  const form = $('#transaction-form');
  form.reset();
  renderOptions();
  $('#transaction-error').hidden = true;
  form.elements.transaction_date.value = localDate();
  form.elements.transaction_date.max = localDate();
  form.elements.event_date.value = localDate();
  form.elements.event_date.min = localDate();
  const nextHour = new Date(Date.now() + 3600000);
  form.elements.event_time.value = `${String(nextHour.getHours()).padStart(2, '0')}:00`;
  const option = form.elements.package_id.selectedOptions[0];
  if (option?.dataset.duration) form.elements.duration_minutes.value = option.dataset.duration;
  $('#transaction-dialog').showModal();
  updateTransactionTotal();
}

async function submitTransaction(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  const { price, rule, discount, hint, tax, total } = calculateTotals();
  $('#transaction-error').hidden = true;
  if (!(price > 0)) { showError('#transaction-error', 'Pilih ruang dan isi durasi sesi.'); return; }
  if (hint) { showError('#transaction-error', hint); return; }
  if (discount > price) { showError('#transaction-error', 'Diskon tidak boleh melebihi harga sewa ruang.'); return; }
  if (form.get('event_date') < form.get('transaction_date')) { showError('#transaction-error', 'Tanggal sesi tidak boleh sebelum tanggal transaksi.'); return; }
  const sessionEnd = new Date(`${form.get('event_date')}T${form.get('event_time')}:00${BUSINESS_TZ_OFFSET}`).getTime() + Number(form.get('duration_minutes')) * 60000;
  if (form.get('service_status') === 'Selesai' && sessionEnd > Date.now()) {
    showError('#transaction-error', 'Sesi belum berakhir. Pilih "Terjadwal", lalu tandai selesai setelah sesi berlangsung.');
    return;
  }
  const submitButton = formElement.querySelector('[type="submit"]');
  submitButton.disabled = true;
  try {
    const created = await api('/rest/v1/photobooth_transactions', {
      method: 'POST',
      headers: { Prefer: 'return=representation' },
      body: {
        customer_id: form.get('customer_id'),
        package_id: form.get('package_id'),
        transaction_date: form.get('transaction_date'),
        event_date: form.get('event_date'),
        event_start: `${form.get('event_date')}T${form.get('event_time')}:00${BUSINESS_TZ_OFFSET}`,
        event_type: String(form.get('event_type')).trim(),
        location: 'Studio Kilas',
        duration_minutes: Number(form.get('duration_minutes')),
        package_price: price,
        discount_rule_id: rule?.id || null,
        discount: rule ? 0 : discount,
        discount_amount: rule ? 0 : discount,
        tax_amount: tax,
        total_amount: total,
        service_status: form.get('service_status'),
        notes: String(form.get('notes') || '').trim(),
      },
    });
    $('#transaction-dialog').close();
    await loadData();
    showToast('Transaksi berhasil disimpan');
    if (created?.[0]?.id) openDocument('invoice', created[0].id); // invoice siap dikirim ke pelanggan
  } catch (error) {
    showError('#transaction-error', error.message);
  } finally {
    submitButton.disabled = false;
  }
}

function openPaymentDialog(transactionId) {
  const transaction = state.transactions.find((item) => item.id === transactionId);
  if (!transaction || isCancelled(transaction) || Number(transaction.receivable_amount || 0) <= 0) { showToast('Tidak ada sisa pembayaran'); return; }
  const form = $('#payment-form');
  form.reset();
  $('#payment-error').hidden = true;
  form.elements.transaction_id.value = transaction.id;
  form.elements.payment_date.value = localDate();
  form.elements.payment_date.max = localDate();
  form.elements.payment_date.min = transaction.transaction_date;
  form.elements.amount.value = Number(transaction.receivable_amount);
  form.elements.amount.max = Number(transaction.receivable_amount);
  $('#payment-summary').textContent = `${transaction.transaction_number} untuk ${transaction.customer?.full_name || '-'}. Sisa tagihan ${money(transaction.receivable_amount)}.`;
  closeDialogs();
  $('#payment-dialog').showModal();
}

async function submitPayment(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  const transactionId = form.get('transaction_id');
  const amount = Number(form.get('amount'));
  const transaction = state.transactions.find((item) => item.id === transactionId);
  $('#payment-error').hidden = true;
  if (!transaction || !(amount > 0) || amount > Number(transaction.receivable_amount || 0)) {
    showError('#payment-error', 'Jumlah pembayaran tidak valid atau melebihi sisa tagihan.');
    return;
  }
  const submitButton = formElement.querySelector('[type="submit"]');
  submitButton.disabled = true;
  try {
    const created = await api('/rest/v1/photobooth_payments', {
      method: 'POST',
      headers: { Prefer: 'return=representation' },
      body: { transaction_id: transactionId, payment_date: form.get('payment_date'), amount, method: form.get('method'), notes: String(form.get('notes') || '').trim(), status: 'received' },
    });
    $('#payment-dialog').close();
    await loadData();
    showToast('Pembayaran berhasil dicatat');
    if (created?.[0]?.id) openDocument('receipt', created[0].id); // kuitansi siap dicetak/dikirim
  } catch (error) {
    showError('#payment-error', error.message);
  } finally {
    submitButton.disabled = false;
  }
}

async function completeTransaction(id) {
  const transaction = state.transactions.find((item) => item.id === id);
  if (!transaction) return;
  if (!confirm(`Tandai ${transaction.transaction_number} sebagai selesai dan akui pendapatannya? Status ini tidak dapat dikembalikan.`)) return;
  try {
    await api(`/rest/v1/photobooth_transactions?id=eq.${encodeURIComponent(id)}`, { method: 'PATCH', headers: { Prefer: 'return=minimal' }, body: { service_status: 'Selesai' } });
    closeDialogs();
    await loadData();
    showToast('Sesi selesai dan pendapatan diakui');
  } catch (error) {
    showToast(error.message);
  }
}

// Owner membatalkan langsung; admin mengajukan pembatalan ke owner.
function openCancelDialog(id) {
  const transaction = state.transactions.find((item) => item.id === id);
  if (!transaction) return;
  if (!isOwner() && pendingRequestFor(id, 'cancel')) { showToast('Pengajuan pembatalan untuk transaksi ini masih menunggu owner.'); return; }
  const form = $('#cancel-form');
  form.reset();
  $('#cancel-error').hidden = true;
  form.elements.transaction_id.value = id;
  const paid = Number(transaction.paid_amount || 0);
  $('#cancel-title').textContent = isOwner() ? 'Batalkan transaksi' : 'Ajukan pembatalan';
  $('#cancel-submit').textContent = isOwner() ? 'Batalkan transaksi' : 'Kirim pengajuan ke owner';
  $('#cancel-role-note').textContent = isOwner()
    ? 'Pembatalan langsung diproses beserta jurnalnya.'
    : 'Transaksi belum dibatalkan sampai owner menyetujui. Anda dapat melihat statusnya di Dashboard.';
  $('#cancel-summary').textContent = `${transaction.transaction_number} untuk ${transaction.customer?.full_name || '-'}. Sudah dibayar ${money(paid)}.`;
  $('#cancel-settlement').hidden = paid <= 0;
  closeDialogs();
  $('#cancel-dialog').showModal();
}

async function submitCancel(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  const reason = String(form.get('reason') || '').trim();
  $('#cancel-error').hidden = true;
  if (reason.length < 5) { showError('#cancel-error', 'Tuliskan alasan pembatalan (minimal 5 karakter).'); return; }
  const submitButton = formElement.querySelector('[type="submit"]');
  submitButton.disabled = true;
  try {
    if (isOwner()) {
      await api('/rest/v1/rpc/photobooth_cancel_transaction', { method: 'POST', body: { p_transaction_id: form.get('transaction_id'), p_reason: reason, p_settlement: form.get('settlement') || 'refund' } });
    } else {
      await api('/rest/v1/approval_requests', { method: 'POST', headers: { Prefer: 'return=minimal' },
        body: { transaction_id: form.get('transaction_id'), kind: 'cancel', settlement: form.get('settlement') || 'refund', reason } });
    }
    $('#cancel-dialog').close();
    await loadData();
    showToast(isOwner() ? 'Transaksi dibatalkan' : 'Pengajuan pembatalan dikirim ke owner');
  } catch (error) {
    showError('#cancel-error', /approval_requests_one_pending|duplicate/i.test(error.message) ? 'Pengajuan untuk transaksi ini masih menunggu owner.' : error.message);
  } finally {
    submitButton.disabled = false;
  }
}

function openCorrectionDialog(id) {
  const transaction = state.transactions.find((item) => item.id === id);
  if (!transaction) return;
  if (pendingRequestFor(id, 'correction')) { showToast('Pengajuan koreksi untuk transaksi ini masih menunggu owner.'); return; }
  const form = $('#correction-form');
  form.reset();
  $('#correction-error').hidden = true;
  form.elements.transaction_id.value = id;
  $('#correction-summary').textContent = `${transaction.transaction_number} untuk ${transaction.customer?.full_name || '-'}.`;
  closeDialogs();
  $('#correction-dialog').showModal();
}

async function submitCorrection(event) {
  event.preventDefault();
  const formElement = event.currentTarget;
  const form = new FormData(formElement);
  try {
    await api('/rest/v1/approval_requests', { method: 'POST', headers: { Prefer: 'return=minimal' },
      body: { transaction_id: form.get('transaction_id'), kind: 'correction', reason: String(form.get('reason')).trim() } });
    $('#correction-dialog').close();
    await loadData();
    showToast('Pengajuan koreksi dikirim ke owner');
  } catch (error) {
    showError('#correction-error', /duplicate/i.test(error.message) ? 'Pengajuan koreksi untuk transaksi ini masih menunggu owner.' : error.message);
  }
}

// ---------------- Detail transaksi + jurnal yang terbentuk ----------------

function closeDialogs() {
  $$('dialog[open]').forEach((dialog) => dialog.close());
}

async function openDetail(id) {
  const item = state.transactions.find((transaction) => transaction.id === id);
  if (!item) return;
  const payments = state.payments.filter((payment) => payment.transaction_id === id)
    .sort((a, b) => String(a.payment_date + a.created_at).localeCompare(String(b.payment_date + b.created_at)));
  const requests = state.requests.filter((request) => request.transaction_id === id);
  $('#detail-title').textContent = item.transaction_number;
  $('#detail-subtitle').textContent = `${item.customer?.full_name || '-'}, ${item.event_type}. Dicatat oleh ${userName(item.recorded_by)}.`;
  const info = [
    ['Ruang', item.package?.name || '-'],
    ['Jadwal', sessionLabel(item)],
    ['Status sesi', SERVICE_LABELS[item.service_status] || item.service_status],
    ['Status bayar', item.payment_status],
  ];
  $('#detail-body').innerHTML = `
    <div class="detail-grid">${info.map(([label, value]) => `<div><span>${label}</span><strong>${escapeHtml(value)}</strong></div>`).join('')}</div>
    ${item.cancellation_reason ? `<p class="detail-note">Alasan pembatalan: ${escapeHtml(item.cancellation_reason)}</p>` : ''}
    <div class="detail-columns">
      <section>
        <h3>Rincian tagihan</h3>
        <table class="statement compact"><tbody>
          <tr><td>Sewa ruang (${Number(item.duration_minutes) / 60} jam)</td><td class="numeric">${money(item.package_price)}</td></tr>
          <tr><td>${item.discount_label ? escapeHtml(item.discount_label) : 'Diskon'}</td><td class="numeric">- ${money(item.discount_amount)}</td></tr>
          <tr><td>Pajak</td><td class="numeric">${money(item.tax_amount)}</td></tr>
          <tr class="subtotal"><td>Total tagihan</td><td class="numeric">${money(item.total_amount)}</td></tr>
          <tr><td>Sudah dibayar</td><td class="numeric">${money(item.paid_amount)}</td></tr>
          <tr class="total"><td>Sisa tagihan</td><td class="numeric">${money(item.receivable_amount)}</td></tr>
        </tbody></table>
        <h3>Pembayaran</h3>
        ${payments.length ? `<ul class="detail-list">${payments.map((payment) => `<li><div><strong>${escapeHtml(payment.payment_number)}</strong><small>${escapeHtml(payment.payment_date)}, ${METHOD_LABELS[payment.method] || payment.method}, oleh ${escapeHtml(userName(payment.recorded_by))}${payment.status === 'refunded' ? ', dikembalikan' : ''}</small></div><div class="detail-list-end"><b>${money(payment.amount)}</b><button type="button" class="table-action" data-receipt="${payment.id}">Kuitansi</button></div></li>`).join('')}</ul>` : '<p class="muted-text">Belum ada pembayaran.</p>'}
        ${requests.length ? `<h3>Pengajuan</h3><ul class="detail-list">${requests.map((request) => `<li><div><strong>${escapeHtml(requestKindLabel(request))}</strong><small>${escapeHtml(request.reason)}${request.decision_note ? `. Owner: ${escapeHtml(request.decision_note)}` : ''}</small></div><span class="status ${statusClass(request.status)}">${REQUEST_LABELS[request.status]}</span></li>`).join('')}</ul>` : ''}
      </section>
      <section>
        <h3>Jurnal yang terbentuk</h3>
        <div id="detail-journals" class="detail-journals"><p class="muted-text">Memuat jurnal...</p></div>
      </section>
    </div>`;

  const actions = [`<button type="button" class="secondary icon-text" data-invoice="${item.id}"><i data-lucide="file-text"></i><span>Invoice</span></button>`];
  if (!isCancelled(item) && Number(item.receivable_amount) > 0) actions.push(`<button type="button" class="primary" data-pay="${item.id}">Catat pembayaran</button>`);
  if (item.service_status === 'Menunggu Pelaksanaan' && sessionEnded(item)) actions.push(`<button type="button" class="primary" data-complete="${item.id}">Tandai selesai</button>`);
  if (item.service_status === 'Menunggu Pelaksanaan') actions.push(`<button type="button" class="danger-outline" data-cancel="${item.id}">${isOwner() ? 'Batalkan' : 'Ajukan pembatalan'}</button>`);
  if (!isOwner()) actions.push(`<button type="button" class="secondary" data-correction="${item.id}">Ajukan koreksi</button>`);
  actions.push('<button type="button" class="secondary" data-close>Tutup</button>');
  $('#detail-actions').innerHTML = actions.join('');
  $('#detail-actions [data-close]').addEventListener('click', () => $('#detail-dialog').close());
  if (window.lucide) window.lucide.createIcons();
  if (!$('#detail-dialog').open) $('#detail-dialog').showModal();

  // Jurnal transaksi ini dan pembayarannya (admin hanya dapat membaca jurnal jenis ini - dijaga RLS).
  const ids = [id, ...payments.map((payment) => payment.id)];
  try {
    const journals = await api(`/rest/v1/photobooth_journals?select=*,lines:photobooth_journal_lines(debit,credit,account:photobooth_accounts(code,name))&reference_id=in.(${ids.join(',')})&order=journal_date.asc,journal_number.asc`);
    $('#detail-journals').innerHTML = journals.length ? journals.map((journal) => {
      const lines = (journal.lines || []).map((line) => ({ ...line, account: first(line.account) })).sort((a, b) => Number(b.debit) - Number(a.debit));
      return `<div class="journal-card">
          <div class="journal-card-head"><strong>${escapeHtml(journal.journal_number)}</strong><span>${escapeHtml(journal.journal_date)}</span></div>
          <small>${escapeHtml(journal.description)}</small>
          <table><tbody>${lines.map((line) => `<tr><td class="${Number(line.debit) > 0 ? '' : 'credit-line'}">${escapeHtml(line.account?.code || '')} ${escapeHtml(line.account?.name || '')}</td><td class="numeric">${Number(line.debit) > 0 ? money(line.debit) : ''}</td><td class="numeric">${Number(line.credit) > 0 ? money(line.credit) : ''}</td></tr>`).join('')}</tbody></table>
        </div>`;
    }).join('') : '<p class="muted-text">Belum ada jurnal. Jurnal terbentuk saat ada pembayaran atau sesi ditandai selesai.</p>';
  } catch (error) {
    $('#detail-journals').innerHTML = `<p class="muted-text">${escapeHtml(error.message)}</p>`;
  }
}

// ---------------- Inisialisasi ----------------

function showLogin(message = '') {
  $('#login-screen').hidden = false;
  $('#app').hidden = true;
  $('#login-error').textContent = message;
  $('#login-error').hidden = !message;
}

async function showApp() {
  try {
    const profile = await api(`/rest/v1/app_users?select=*&email=eq.${encodeURIComponent(myEmail())}`);
    if (!profile[0] || !profile[0].active) {
      const email = myEmail();
      clearSession();
      showLogin(profile[0]
        ? `Akun ${email} sudah dinonaktifkan. Hubungi owner.`
        : `Akun ${email} belum terdaftar. Owner dapat menambahkannya di menu Pengguna.`);
      return;
    }
    state.me = profile[0];
    $('#login-screen').hidden = true;
    $('#app').hidden = false;
    applyRole();
    showView('dashboard');
    showMasterTab('customers');
    await loadData();
    showView('dashboard');
  } catch (error) {
    if (!state.token) return;
    showLogin(`${error.message} Pastikan schema database sudah dijalankan.`);
  }
}

function init() {
  $('#login-form').addEventListener('submit', async (event) => {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const button = event.currentTarget.querySelector('[type="submit"]');
    button.disabled = true;
    try {
      await login(String(form.get('email')).trim(), String(form.get('password')));
      $('#login-error').hidden = true;
      await showApp();
    } catch (error) {
      showLogin(error.message);
    } finally {
      button.disabled = false;
    }
  });
  $('#toggle-password').addEventListener('click', (event) => {
    const input = $('#login-password');
    const show = input.type === 'password';
    input.type = show ? 'text' : 'password';
    const button = event.currentTarget;
    button.setAttribute('aria-pressed', String(show));
    button.setAttribute('aria-label', show ? 'Sembunyikan password' : 'Tampilkan password');
    button.innerHTML = `<i data-lucide="${show ? 'eye-off' : 'eye'}"></i>`;
    if (window.lucide) window.lucide.createIcons();
  });
  $('#logout-button').addEventListener('click', logout);
  $$('.nav').forEach((link) => link.addEventListener('click', () => showView(link.dataset.view)));
  $('#mobile-menu-button').addEventListener('click', () => setSidebar(true));
  $('#sidebar-overlay').addEventListener('click', () => setSidebar(false));
  $('#bell-button').addEventListener('click', () => showView(isOwner() ? 'approvals' : 'dashboard'));
  $('#new-transaction-button').addEventListener('click', openTransactionDialog);
  $$('dialog [data-close]').forEach((button) => button.addEventListener('click', () => button.closest('dialog').close()));

  $('#transaction-form').addEventListener('submit', submitTransaction);
  $('#payment-form').addEventListener('submit', submitPayment);
  $('#cancel-form').addEventListener('submit', submitCancel);
  $('#correction-form').addEventListener('submit', submitCorrection);
  $('#settings-form').addEventListener('submit', submitSettings);
  $('#profile-form').addEventListener('submit', submitProfile);
  $('#document-print').addEventListener('click', printDocument);
  $('#document-whatsapp').addEventListener('click', sendWhatsApp);
  $('#promo-form').addEventListener('submit', submitPromo);
  $('#user-form').addEventListener('submit', submitUser);
  $('#customer-form').addEventListener('submit', (event) => submitCustomer(event).catch((error) => showToast(error.message)));
  $('#approvals-pending').addEventListener('submit', submitDecision);
  $('#package-list').addEventListener('submit', submitRate);

  $('#transaction-search').addEventListener('input', renderTransactions);
  $('#payment-filter').addEventListener('change', renderTransactions);
  $('#payment-method-filter').addEventListener('change', renderPayments);
  $('#payment-recorder-filter').addEventListener('change', renderPayments);
  $('#apply-report').addEventListener('click', renderReport);
  ['#ledger-account', '#ledger-start', '#ledger-end'].forEach((id) => $(id).addEventListener('change', renderLedger));
  $('#trialbalance-date').addEventListener('change', renderTrialBalance);
  ['package_id', 'discount_rule_id'].forEach((name) => $(`#transaction-form [name="${name}"]`).addEventListener('change', updateTransactionTotal));
  ['duration_minutes', 'discount'].forEach((name) => $(`#transaction-form [name="${name}"]`).addEventListener('input', updateTransactionTotal));

  document.addEventListener('click', (event) => {
    const target = event.target.closest('[data-open-view],[data-complete],[data-pay],[data-cancel],[data-correction],[data-detail],[data-master-tab],[data-toggle-rule],[data-toggle-user],[data-invoice],[data-receipt]');
    if (!target) return;
    if (target.dataset.openView) showView(target.dataset.openView);
    else if (target.dataset.complete) completeTransaction(target.dataset.complete);
    else if (target.dataset.pay) openPaymentDialog(target.dataset.pay);
    else if (target.dataset.cancel) openCancelDialog(target.dataset.cancel);
    else if (target.dataset.correction) openCorrectionDialog(target.dataset.correction);
    else if (target.dataset.detail) openDetail(target.dataset.detail);
    else if (target.dataset.invoice) openDocument('invoice', target.dataset.invoice);
    else if (target.dataset.receipt) openDocument('receipt', target.dataset.receipt);
    else if (target.dataset.masterTab) showMasterTab(target.dataset.masterTab);
    else if (target.dataset.toggleRule) toggleRule(target.dataset.toggleRule, target.dataset.active === 'true');
    else if (target.dataset.toggleUser) toggleUser(target.dataset.toggleUser, target.dataset.active === 'true');
  });
  document.addEventListener('keydown', (event) => { if (event.key === 'Escape') setSidebar(false); });

  if (window.lucide) window.lucide.createIcons();
  if (restoreSession()) showApp();
  else showLogin();
}

document.addEventListener('DOMContentLoaded', init);
