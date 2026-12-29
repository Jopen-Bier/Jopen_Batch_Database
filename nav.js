// ============================================================================
// nav.js — gedeelde navigatiebalk
//
// Vereist op de pagina:
//   1. supabase-js + config.js al geladen (zie config.js voor volgorde)
//   2. Een leeg element ergens in de <body>:  <div id="jopen-nav"></div>
//
// Nieuwe module toevoegen? Voeg 'm hieronder toe aan JOPEN_MODULES — hij
// verschijnt dan automatisch in de navigatiebalk van elke pagina.
// ============================================================================

// Pagina's die iedereen (ook uitgelogd) moet kunnen bereiken -- anders kan
// niemand ooit meer inloggen of een uitnodiging accepteren.
const JOPEN_PUBLIEKE_PAGINAS = ['login.html', 'accept-invite.html'];

// Meteen (synchroon, dus vóór er ook maar iets van de rest van de pagina
// zichtbaar wordt) een overlay tonen die de hele pagina afdekt, op de
// publieke pagina's na. Wordt pas weer weggehaald zodra vereisIngelogd()
// bevestigt dat er een sessie is -- bij geen sessie blijft de overlay
// gewoon staan terwijl de pagina naar login.html doorstuurt.
if (!JOPEN_PUBLIEKE_PAGINAS.includes(window.location.pathname.split('/').pop())) {
  const overlay = document.createElement('div');
  overlay.id = 'jopen-auth-overlay';
  overlay.style.cssText = 'position:fixed; inset:0; background:#f4f4f2; z-index:99999;';
  document.documentElement.appendChild(overlay);
}

// The Home page (index.html) makes its boxes from this list: same groups, same
// order, same rights; `description` is the text on the tile.
// Ingedeeld in groepen, zodat de navigatiebalk
// niet blijft groeien met losse links naarmate er modules bijkomen. Nieuwe
// module toevoegen? Voeg 'm toe aan de juiste groep hieronder (of maak een
// nieuwe groep als het ergens anders bij hoort) -- verschijnt dan automatisch
// als item in de bijbehorende dropdown.
// moduleKey koppelt een nav-item aan een rij in permission_modules, zodat
// renderNav() 'm kan verbergen als de rol van de gebruiker geen "can_view"
// heeft voor die module. Items zonder moduleKey worden nooit verborgen.
const JOPEN_MODULE_GROEPEN = [
  { naam: 'Batch reports', items: [
      { naam: 'Batch creation', href: 'batchcreation.html', description: 'Pick a recipe and assign a batch number.', moduleKey: 'batches' },
      { naam: 'Active batches', href: 'active-batches.html', description: 'Every batch in progress, by stage.', moduleKey: 'batches' },
      { naam: 'All batches', href: 'all-batches.html', description: 'Table of all batch reports · search and filter.', moduleKey: 'batches' },
  ]},
  { naam: 'Planning', items: [
      { naam: 'Brewing planning', href: 'brouwplanning.html', description: 'Long-term brewing schedule: JK, WP 60HL, WP 120HL, WP 320HL.', moduleKey: 'brewing_planning' },
      { naam: 'Filling overview', href: 'filling-overview.html', description: 'What was filled per week, per package and client.', moduleKey: 'batches' },
  ]},
  { naam: 'Databases', items: [
      { naam: 'Recipes', href: 'receptoverzicht.html', description: 'View, search and edit recipes.', moduleKey: 'recipes' },
      { naam: 'Ingredients', href: 'ingredienten.html', description: 'View, search and edit raw materials.', moduleKey: 'ingredients' },
      // Packaged goods: tab Products & EAN (module products) + SKUs / Materials (module packaging)
      { naam: 'Packaged goods', href: 'packaging.html', description: 'Products & EAN, SKUs and packaging materials.', moduleKey: 'packaging', moduleKeys: ['products', 'packaging'] },
      { naam: 'Suppliers & brewers', href: 'suppliers.html', description: 'The suppliers of our materials and the breweries we brew for.', moduleKey: 'suppliers' },
  ]},
  { naam: 'Inventory', items: [
      // Book in material has no menu item of its own (29-12-2026): it opens from the
      // Stock overview ("+ Book in material") and from Ordering ("Book in" per line).
      { naam: 'Stock overview', href: 'voorraad-overzicht.html', description: 'Current stock, low-stock alerts and projected shortages; book in material from here.', pages: ['voorraad-inboeken.html', 'stock-bookings.html'], moduleKey: 'inventory' },
      { naam: 'Manual booking', href: 'voorraad-uitboeken.html', description: 'Book out material by hand: batch additions, spoilage, corrections and material on loan.', moduleKey: 'inventory' },
      { naam: 'Accounting sign-off', href: 'voorraad-uitboeken.html#accounting', description: 'Sign off the book-outs per month for the accounts.', moduleKey: 'inventory' },
      // Ordering: two pages with folder tabs (Order materials / Ordered materials)
      { naam: 'Ordering', href: 'order-materials.html', description: 'Order materials at a supplier (the email opens in Outlook), follow what is still to come, book deliveries in and keep the contracts.', pages: ['ordered-materials.html', 'contracts.html'], moduleKey: 'inventory' },
      { naam: 'Consumption forecast', href: 'verbruiksprognose.html', description: 'Raw material consumption based on the brew planning.', moduleKey: 'brewing_planning' },
  ]},
  { naam: 'Lab', items: [
      // Lab: result entry, status by tank and physical results (module lab)
      { naam: 'Lab results', href: 'lab.html', description: 'Add samples, enter results against the spec, status by tank and physical results.', moduleKey: 'lab' },
      // Micro: plating rounds, day sheet, plate counts and micro results (module lab)
      { naam: 'Micro', href: 'lab-micro.html', description: 'Plating rounds, the day sheet, plate counts and micro results.', moduleKey: 'lab' },
      // Control charts & weekly FTR report (view lab or batches)
      { naam: 'Control charts & FTR', href: 'lab-charts.html', description: 'Control chart per beer and parameter, and the weekly First Time Right report.', moduleKey: 'lab', moduleKeys: ['lab', 'batches'] },
      // Micro trends: failure rate per place, as the Dashboard of the micro workbook
      { naam: 'Micro trends', href: 'lab-charts.html#micro', description: 'Failure rate of the micro samples per place.', moduleKey: 'lab', moduleKeys: ['lab', 'batches'] },
  ]},
  { naam: 'Sensory', items: [
      { naam: 'Tasting', href: 'tasting.html', description: 'The open tests: rate the beers on your phone.', moduleKey: 'tasting' },
      { naam: 'Manage tests', href: 'tasting-admin.html', description: 'Test sessions, results, taste profiles and the aroma list.', moduleKey: 'tasting', needsEdit: true },
      { naam: 'Reports', href: 'tasting-reports.html', description: 'Results per batch, scores over time, spider diagram and attendance.', moduleKey: 'tasting', needsEdit: true },
  ]},
  { naam: 'Analytics', items: [
      { naam: 'Quality Assurance', href: 'analytics.html', description: 'Intake control of book-ins (CoA sign-off), product sheet status and allergen declarations.', moduleKey: 'analytics' },
      { naam: 'Recipe analytics', href: 'recipe-analytics.html', description: 'Losses per recipe over its closed batches · compare recipes.', moduleKey: 'analytics' },
  ]},
  { naam: 'Configuration', items: [
      // Settings: each group has its own module (settings.html SETTINGS_GROUP_MODULES)
      { naam: 'Settings', href: 'settings.html', description: 'The lists and defaults that the other pages use.', moduleKey: 'settings', moduleKeys: ['settings', 'settings_qa'] },
  ]},
];

// Users, User Roles en Status blijven hardcoded admin-only (account-achtig
// van aard / beheert de rechten zelf, dus bewust GEEN permission_modules-rij
// die instelbaar is -- zie ook rollen.html, dat User Management en Role
// Management zelf ook altijd als vergrendeld toont).
const JOPEN_ADMIN_PAGINAS = [
  { naam: 'Users', href: 'gebruikers.html' },
  { naam: 'User Roles', href: 'rollen.html' },
  { naam: 'Status', href: 'status.html' },
];

// Interne (snake_case) rolnaam -> leesbaar label, zelfde principe als
// statusLabel()/locatieLabel() elders in de app.
const JOPEN_ROL_LABELS = { admin: 'Admin', head_brewer: 'Head brewer', brewer: 'Brewer', planner: 'Planner', qa: 'QA', viewer: 'Viewer' };
function rolLabel(rol) { return JOPEN_ROL_LABELS[rol] || rol; }

// Rechten van de huidige gebruiker, per module_key: {view, edit, delete}.
// Admin krijgt dit hardcoded (nooit via de tabel) zodat een fout in
// role_permissions een admin nooit buiten zijn eigen systeem kan sluiten.
let _jopenRechtenCache = null;
let _jopenRightsInFlight = null;   // the request in flight: menu and page share it
async function jopenHaalRechten() {
  if (_jopenRechtenCache) return _jopenRechtenCache;
  if (!_jopenRightsInFlight) _jopenRightsInFlight = jopenLoadRights().finally(() => { _jopenRightsInFlight = null; });
  return _jopenRightsInFlight;
}

async function jopenLoadRights() {
  const gebruiker = await getCurrentUser();
  if (!gebruiker) { _jopenRechtenCache = {}; return _jopenRechtenCache; }

  if (gebruiker.isAdmin) {
    const { data: modules } = await supabaseClient.from('permission_modules').select('module_key');
    const alles = {};
    (modules || []).forEach(m => { alles[m.module_key] = { view: true, edit: true, delete: true }; });
    _jopenRechtenCache = alles;
    return _jopenRechtenCache;
  }

  if (!gebruiker.roleId) { _jopenRechtenCache = {}; return _jopenRechtenCache; }

  const { data } = await supabaseClient
    .from('role_permissions')
    .select('module_key, can_view, can_edit, can_delete')
    .eq('role_id', gebruiker.roleId);

  const rechten = {};
  (data || []).forEach(r => { rechten[r.module_key] = { view: r.can_view, edit: r.can_edit, delete: r.can_delete }; });
  _jopenRechtenCache = rechten;
  return _jopenRechtenCache;
}

// Cache leegmaken bij het (opnieuw) inloggen, zodat een andere gebruiker op
// hetzelfde apparaat niet de rechten van de vorige gebruiker meekrijgt.
function jopenWisRechtenCache() { _jopenRechtenCache = null; }

async function magBekijkenModule(moduleKey) { const r = await jopenHaalRechten(); return !!(r[moduleKey] && r[moduleKey].view); }
async function magBewerkenModule(moduleKey) { const r = await jopenHaalRechten(); return !!(r[moduleKey] && r[moduleKey].edit); }
async function magVerwijderenModule(moduleKey) { const r = await jopenHaalRechten(); return !!(r[moduleKey] && r[moduleKey].delete); }

/**
 * Stuurt direct door naar login.html als er geen ingelogde gebruiker is,
 * behalve op de paar pagina's die per definitie ook zonder login bereikbaar
 * moeten zijn. Haalt anders de overlay hierboven weer weg.
 *
 * Let op: dit is een UX-maatregel, geen beveiligingsgrens op zich -- de
 * daadwerkelijke bescherming van gegevens loopt via RLS-policies in
 * Supabase. Deze check voorkomt alleen dat de pagina's/navigatie zichtbaar
 * zijn zonder in te loggen.
 */
// Two-factor authentication (security phase 5). The page where it is set up
// or the code is entered; every other page sends a user there first when
// jopenNeedsMfaStep() says so. The database enforces the same rule
// (mfa_satisfied()), so this only spares the user a page without data.
const JOPEN_MFA_PAGE = 'mfa.html';

// True when this session still has to set up an authenticator or enter its
// code: the user set one up (always needs the code), or the role requires one.
async function jopenNeedsMfaStep(user) {
  const { data, error } = await supabaseClient.auth.mfa.getAuthenticatorAssuranceLevel();
  if (error || !data) return false;
  if (data.currentLevel === 'aal2') return false;
  if (data.nextLevel === 'aal2') return true;
  return !!(user && user.mfaRequired);
}

async function vereisIngelogd() {
  const huidigePagina = window.location.pathname.split('/').pop();
  if (JOPEN_PUBLIEKE_PAGINAS.includes(huidigePagina)) return true;

  const gebruiker = await getCurrentUser();
  if (!gebruiker) {
    const terugNaar = encodeURIComponent(huidigePagina + window.location.search);
    window.location.replace(`login.html?redirect=${terugNaar}`);
    return false;
  }
  if (huidigePagina !== JOPEN_MFA_PAGE && await jopenNeedsMfaStep(gebruiker)) {
    const terugNaar = encodeURIComponent(huidigePagina + window.location.search);
    window.location.replace(`${JOPEN_MFA_PAGE}?redirect=${terugNaar}`);
    return false;
  }
  const overlay = document.getElementById('jopen-auth-overlay');
  if (overlay) overlay.remove();
  return true;
}

// Which menu item is the current page. An item with a #hash (e.g. Accounting
// sign-off, Micro trends) is active only on that hash; then the item for the
// same page without a hash is not.
function jopenIsOpItem(groepen, pagina, hash) {
  const alle = groepen.flatMap((g) => g.items);
  const hashTreffer = (m) => m.href.includes('#') && m.href === pagina + hash;
  const viaHash = alle.some(hashTreffer);
  return (m) => (m.href.includes('#') ? hashTreffer(m)
    : !viaHash && (m.href === pagina || (m.pages || []).includes(pagina)));
}

// A menu link to another #hash of the same page does not reload it: move the
// highlight along (the dropdown items are in the same order as the groups).
let jopenNavZichtbaar = [];
window.addEventListener('hashchange', () => {
  const isOp = jopenIsOpItem(jopenNavZichtbaar, window.location.pathname.split('/').pop(), window.location.hash);
  jopenNavZichtbaar.forEach((groep, i) => {
    const btn = document.querySelector(`.jopen-nav-categorie-btn[data-categorie-idx="${i}"]`);
    const links = document.querySelectorAll(`.jopen-nav-categorie-menu[data-categorie-idx="${i}"] a.jopen-nav-dropdown-item`);
    if (btn) btn.classList.toggle('actief', groep.items.some(isOp));
    groep.items.forEach((m, j) => { if (links[j]) links[j].classList.toggle('actief', isOp(m)); });
  });
});

async function renderNav(huidigeGebruiker) {
  const container = document.getElementById('jopen-nav');
  if (!container) return;

  const huidigePagina = window.location.pathname.split('/').pop();
  const isAdmin = !!huidigeGebruiker?.isAdmin;
  const rechten = huidigeGebruiker ? await jopenHaalRechten() : {};

  // Groepen filteren op zichtbare items (can_view voor de moduleKey, of geen
  // moduleKey -- die worden nooit verborgen), en lege groepen weglaten.
  const zichtbareGroepen = JOPEN_MODULE_GROEPEN
    .map(groep => ({ ...groep, items: groep.items.filter(m => {
      // moduleKeys: visible with view rights on any of these modules
      const keys = m.moduleKeys || (m.moduleKey ? [m.moduleKey] : []);
      // needsEdit: only for roles that may edit the module
      return !keys.length || keys.some(k => rechten[k] && (m.needsEdit ? rechten[k].edit : rechten[k].view));
    }) }))
    .filter(groep => groep.items.length > 0);
  // Home shows the same groups as tiles
  document.dispatchEvent(new CustomEvent('jopen:menu', { detail: zichtbareGroepen }));

  const categorieenHtml = zichtbareGroepen.map((groep, i) => {
    // pages: other pages that belong to the same menu item (e.g. tabs)
    const isOpItem = jopenIsOpItem(zichtbareGroepen, huidigePagina, window.location.hash);
    jopenNavZichtbaar = zichtbareGroepen;
    const bevatActieve = groep.items.some(isOpItem);
    const itemsHtml = groep.items.map(m => {
      const isActief = isOpItem(m);
      return `<a href="${m.href}" class="jopen-nav-dropdown-item${isActief ? ' actief' : ''}">${m.naam}</a>`;
    }).join('');
    return `
      <div class="jopen-nav-categorie-wrap">
        <button type="button" class="jopen-nav-categorie-btn${bevatActieve ? ' actief' : ''}" data-categorie-idx="${i}">
          ${groep.naam} <span class="jopen-nav-categorie-caret">&#9662;</span>
        </button>
        <div class="jopen-nav-dropdown jopen-nav-categorie-menu" data-categorie-idx="${i}" style="display:none;">
          ${itemsHtml}
        </div>
      </div>`;
  }).join('');

  const adminLinksHtml = isAdmin
    ? JOPEN_ADMIN_PAGINAS.map(m => {
        const isActief = m.href === huidigePagina;
        return `<a href="${m.href}" class="jopen-nav-dropdown-item${isActief ? ' actief' : ''}">${m.naam}</a>`;
      }).join('')
    : '';

  const rechterkant = huidigeGebruiker
    ? `<div class="jopen-nav-gebruiker-wrap">
         <button id="jopen-gebruiker-btn" class="jopen-nav-gebruiker-btn">
           ${escapeHtml(huidigeGebruiker.name)} <span class="jopen-nav-rol">(${escapeHtml(rolLabel(huidigeGebruiker.roleName || '—'))})</span>
           <span class="jopen-nav-caret">&#9662;</span>
         </button>
         <div id="jopen-gebruiker-menu" class="jopen-nav-dropdown" style="display:none;">
           ${adminLinksHtml}
           ${adminLinksHtml ? '<div class="jopen-nav-dropdown-divider"></div>' : ''}
           <a href="${JOPEN_MFA_PAGE}" class="jopen-nav-dropdown-item${huidigePagina === JOPEN_MFA_PAGE ? ' actief' : ''}">Two-factor authentication</a>
           <button id="jopen-uitloggen-btn" class="jopen-nav-dropdown-item">Log out</button>
         </div>
       </div>`
    : `<a href="login.html" class="jopen-nav-link">Log in</a>`;

  container.innerHTML = `
    <nav class="jopen-nav">
      <a href="index.html" class="jopen-nav-merk" style="text-decoration:none; color:inherit;">
        <span class="jopen-nav-logo-wrap"><img src="jopen-logo.png" alt="Jopen" class="jopen-nav-logo" /></span>
        Jopen
      </a>
      ${zichtbareGroepen.length ? '<button type="button" id="jopen-menu-btn" class="jopen-nav-menu-btn" aria-expanded="false" aria-controls="jopen-nav-links"><span aria-hidden="true">&#9776;</span> Menu</button>' : ''}
      <div class="jopen-nav-links" id="jopen-nav-links">${categorieenHtml}</div>
      <div class="jopen-nav-rechts">${rechterkant}</div>
    </nav>
  `;

  const uitlogBtn = document.getElementById('jopen-uitloggen-btn');
  if (uitlogBtn) uitlogBtn.addEventListener('click', uitloggen);

  // Narrow screens: the groups are behind the Menu button (jopen-shared.css)
  const navEl = container.querySelector('.jopen-nav');
  const menuBtn = document.getElementById('jopen-menu-btn');
  function setMenuOpen(isOpen) {
    if (!menuBtn) return;
    navEl.classList.toggle('is-open', isOpen);
    menuBtn.setAttribute('aria-expanded', String(isOpen));
  }

  // Alle open dropdowns (categorieën + gebruikersmenu) sluiten, op een
  // eventuele uitzondering na -- gebruikt bij het openen van een nieuwe.
  function sluitAlleMenus(exceptEl) {
    document.querySelectorAll('.jopen-nav-categorie-menu').forEach(menu => {
      if (menu !== exceptEl) menu.style.display = 'none';
    });
    const gebruikerMenu = document.getElementById('jopen-gebruiker-menu');
    if (gebruikerMenu && gebruikerMenu !== exceptEl) gebruikerMenu.style.display = 'none';
  }

  if (menuBtn) {
    menuBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      const isOpen = !navEl.classList.contains('is-open');
      sluitAlleMenus();
      setMenuOpen(isOpen);
      // Start with the group of this page unfolded
      const current = container.querySelector('.jopen-nav-categorie-btn.actief');
      if (isOpen && current) current.nextElementSibling.style.display = 'block';
    });
  }

  container.querySelectorAll('.jopen-nav-categorie-btn').forEach(btn => {
    const idx = btn.dataset.categorieIdx;
    const menu = container.querySelector(`.jopen-nav-categorie-menu[data-categorie-idx="${idx}"]`);
    btn.addEventListener('click', (e) => {
      e.stopPropagation();
      const wasOpen = menu.style.display !== 'none';
      sluitAlleMenus();
      menu.style.display = wasOpen ? 'none' : 'block';
    });
  });

  const gebruikerBtn = document.getElementById('jopen-gebruiker-btn');
  const gebruikerMenu = document.getElementById('jopen-gebruiker-menu');
  if (gebruikerBtn && gebruikerMenu) {
    gebruikerBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      const wasOpen = gebruikerMenu.style.display !== 'none';
      sluitAlleMenus();
      setMenuOpen(false);
      gebruikerMenu.style.display = wasOpen ? 'none' : 'block';
    });
  }

  document.addEventListener('click', () => { sluitAlleMenus(); setMenuOpen(false); });
  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') return;
    if (navEl.classList.contains('is-open')) menuBtn.focus();
    sluitAlleMenus();
    setMenuOpen(false);
  });
}

// The nav bar stays at the top of the screen (jopen-shared.css). Its height
// goes into --jopen-nav-h so other sticky bars (batch report tabs) sit right
// below it; the bar can wrap to more lines on narrow screens.
function jopenVolgNavHoogte() {
  const container = document.getElementById('jopen-nav');
  if (!container || typeof ResizeObserver === 'undefined') return;
  const zet = () => document.documentElement.style.setProperty('--jopen-nav-h', container.offsetHeight + 'px');
  new ResizeObserver(zet).observe(container);
  zet();
}

async function initJopenNav() {
  const magDoorgaan = await vereisIngelogd();
  if (!magDoorgaan) return; // pagina stuurt door naar login.html, verder niets doen

  const gebruiker = await getCurrentUser();
  await renderNav(gebruiker);
  jopenVolgNavHoogte();

  onAuthChange(async () => {
    jopenWisRechtenCache();
    const opnieuw = await getCurrentUser();
    await renderNav(opnieuw);
  });
}

document.addEventListener('DOMContentLoaded', initJopenNav);
