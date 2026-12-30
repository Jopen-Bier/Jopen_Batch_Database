# Backup & restore — Jopen Batch Database

Supabase maakt op het **Free plan geen eigen backups**. Alles hieronder is
dus het enige vangnet. Bewaar deze handleiding ergens waar je ook bij kunt
als de app zelf onbereikbaar is.

Doelen (hoeveel dataverlies, hoe snel terug), eerste stappen per incident en
alles wat **niet** in de backup zit: `docs/security/recovery-plan.md`.

## Wat wordt er gebackupt

| Wat | Waar | Hoe vaak | Bewaard |
|---|---|---|---|
| Onze tabellen (`public` en alle andere eigen schema's, zie `eigen_schemas.sql`) | `Jopen_Database_Backup` → `dumps/jopen_backup_<datum>.dump` | elke nacht | 30 dagen in de map, ouder via git-historie |
| Gebruikersaccounts (`auth.users`, `auth.identities`) | `Jopen_Database_Backup` → `dumps/jopen_auth_<datum>.dump` | elke nacht | idem |
| Buckets met limieten, Storage-policies (wie een bestand mag openen) en de lijst met uitgevoerde migraties | `Jopen_Database_Backup` → `dumps/jopen_project_<datum>.sql` (sinds 30-12-2026) | elke nacht | idem |
| Rij-aantallen per tabel | `Jopen_Database_Backup` → `manifests/jopen_backup_<datum>.json` | elke nacht | idem |
| Storage-bestanden (alle buckets) | `Jopen_Storage_Backup` → `bestanden/<bucket>/<pad>` | elke nacht, alleen wijzigingen | huidige stand in de map, oude/verwijderde versies via git-historie |

**Niet** in de backup: Edge Functions (staan als code in deze repo onder
`supabase/functions/`), project-instellingen in het Dashboard (Auth-instellingen,
Redirect URLs, secrets van Edge Functions) en de inhoud van andere
Supabase-schema's (`storage`, `realtime`, …) die bij een nieuw project vanzelf
weer bestaan.

## Hoe weet ik dat het werkt

- **Elke nacht** wordt de dump direct proef-teruggezet in een wegwerp-Postgres
  en wordt het aantal rijen per tabel vergeleken met productie. Kan de backup
  niet worden teruggezet, dan wordt de run **rood** (de dump wordt dan wél
  bewaard).
- **Elke maandag** haalt de workflow *Restore test* de nieuwste backup op uit
  de backup-repo (zoals je dat in een noodsituatie ook zou doen), zet hem
  terug en vergelijkt met het manifest. Sinds security phase 6 ook: een
  app-rooktest op de teruggezette kopie (`smoke_test.sql`: rechten, RLS,
  tweestapsverificatie, views, en dat een proever in Sensory alleen de eigen
  beoordelingen ziet) en een controle dat de Storage-spiegel compleet
  en leesbaar is (`verify_storage_backup.py`). Een oudere datum (> 30 dagen)
  haalt hij zelf uit de git-historie van de backup-repo.
- Een mislukte geplande run levert een mail op aan degene die het laatst de
  `cron`-regel in de workflow heeft aangepast. Kijk anders af en toe in de
  **Actions**-tab.

## Noodrestore naar een nieuw Supabase-project

Stappen 4 t/m 7 draaien ook elke nacht in de proef-restore (`herstel.sh`).
Getest tegen een nagebootst Supabase-project (december 2026). Doe dit nooit
tegen een project dat nog in gebruik is.

1. **Nieuw project aanmaken** in het Supabase Dashboard (regio eu-central-1).
   Noteer het databasewachtwoord.
2. **Backup ophalen.** Clone `Jopen_Database_Backup` en kies de datum
   (meestal de nieuwste). Je hebt `pg_restore` versie 17 nodig.
3. **Connectionstring** van het nieuwe project: Project Settings → Database →
   Connection string → *Session pooler*. Hieronder `$DB`.
   Koppel het project nog **niet** aan GitHub: dat kan pas na stap 7.
4. **Gebruikers terugzetten — in deze volgorde** (de tabellen bestaan al in
   een nieuw project, dus `--data-only`; eerst `users`, dan `identities`,
   anders faalt de foreign key):

   ```bash
   pg_restore --data-only --no-owner --no-privileges --exit-on-error \
     -n auth -t users      -d "$DB" dumps/jopen_auth_<datum>.dump
   pg_restore --data-only --no-owner --no-privileges --exit-on-error \
     -n auth -t identities -d "$DB" dumps/jopen_auth_<datum>.dump
   ```

5. **Onze tabellen terugzetten, met rechten.** Eerst de rollen aanmaken en de
   standaardrechten van een nieuw project uitzetten, daarna de dump:

   ```bash
   psql "$DB" -v ON_ERROR_STOP=1 -f .github/backup/prepare_project.sql
   pg_restore -l dumps/jopen_backup_<datum>.dump | grep -v ' SCHEMA - public ' > lijst.txt
   pg_restore --no-owner --exit-on-error \
     -L lijst.txt -d "$DB" dumps/jopen_backup_<datum>.dump
   ```

   Hier **geen** `--no-privileges` gebruiken. Zonder de rechten uit de dump kan
   iemand die niet is ingelogd tientallen interne functies aanroepen, en werkt
   Sensory voor niemand. De regel `SCHEMA - public` gaat eruit omdat dat
   schema al bestaat.

6. **Controleren**: bepaal de schema's met `.github/backup/eigen_schemas.sql`,
   draai daarna `psql "$DB" -v eigen="<uitkomst>" -f .github/backup/tel_rijen.sql`
   tegen het nieuwe project en vergelijk met `manifests/jopen_backup_<datum>.json`
   (of: `python3 .github/backup/vergelijk_tellingen.py test --manifest … --hersteld …`).
7. **Buckets, Storage-policies en lijst met migraties:**

   ```bash
   psql "$DB" -v ON_ERROR_STOP=1 -f dumps/jopen_project_<datum>.sql
   ```

   Dit maakt de buckets (`batch-documents`, `ingredient-documents`,
   `tasting-images`, `Jopen art`) met hun limieten, de regels wie een bestand
   mag openen, en de lijst met migraties die al zijn uitgevoerd. Zonder die
   lijst probeert de GitHub-koppeling alle oude migraties opnieuw te draaien.

   *Backup van vóór 30-12-2026?* Dan bestaat dit bestand niet. Gebruik het
   bestand van een latere datum, als dat er is, en verwijder eruit de
   migraties die na de datum van de backup zijn gekomen. Is er geen later
   bestand: maak de buckets met de hand aan (alleen `Jopen art` is publiek),
   neem de `storage`-regels over uit de nieuwste migraties die
   `storage.objects` noemen, en registreer elke migratie tot en met de
   backupdatum (`supabase/migrations/README.md`).
8. **Bestanden uploaden**: de inhoud van
   `Jopen_Storage_Backup/bestanden/<bucket>/` in de bucket met dezelfde naam,
   met behoud van de mapstructuur (paden moeten gelijk blijven, de database
   verwijst ernaar).
9. **Schema's aanzetten**: Project Settings → Data API → Exposed schemas:
   `public` en `sensory`. Zonder `sensory` geven de proefpagina's een fout.
   `claude_connector` hoort er **niet** bij.
10. **App omzetten**: nieuwe URL en anon key in `config.js`, Edge Functions
    opnieuw deployen, Auth → URL Configuration (Site URL + Redirect URLs
    inclusief `accept-invite.html`) opnieuw instellen, secrets van de
    workflows bijwerken. Ook: Auth → MFA → TOTP aan, Edge Function-secrets
    (`READER_DB_URL`, `MS_*`), nieuw wachtwoord voor `claude_reader_login` en
    een nieuw connector-token. Volledige lijst: `docs/security/recovery-plan.md`,
    *Not in the backup*. Iedereen stelt daarna zijn authenticator opnieuw in
    (die zitten bewust niet in de backup). Koppel daarna het project aan
    GitHub (Project Settings → Integrations).
11. **Uitproberen** als gewone gebruiker én als admin: een batch met een
    document, een ingrediënt met een document, een labresultaat, de voorraad,
    en in Sensory een sessie met een foto van het bier.

Gebruikers kunnen daarna met hun bestaande wachtwoord inloggen (de hashes
zitten in de auth-dump).

## Eén bestand of een oude versie terughalen

- **Database**: zet de dump van de gewenste datum terug in een *los*
  testproject (of lokale Postgres) en kopieer alleen de benodigde rijen terug.
  Dumps ouder dan 30 dagen: `git log -- dumps/` in de backup-repo en het
  bestand uit die commit halen.
- **Storage-bestand**: in `Jopen_Storage_Backup` via de GitHub-historie van
  het bestand (*History* → oude versie → *Download raw*). Ook verwijderde
  bestanden zijn zo terug te vinden.

## Instellen (eenmalig)

Secrets in de GitHub-environment `production` (Settings → Environments →
production; sinds security phase 3 alleen bruikbaar vanaf `main`, niet meer als
repository-secrets):

| Secret | Inhoud |
|---|---|
| `SUPABASE_DB_URL` | Session pooler connectionstring met wachtwoord |
| `BACKUP_REPO_PAT` | fine-grained PAT, *Contents: Read and write* op **beide** backup-repo's |
| `BACKUP_REPO` | `Jopen-Bier/Jopen_Database_Backup` |
| `STORAGE_BACKUP_REPO` | `Jopen-Bier/Jopen_Storage_Backup` |
| `SUPABASE_SERVICE_ROLE_KEY` | service_role key (Project Settings → API). Geheim houden: geeft volledige toegang. |

Zolang `STORAGE_BACKUP_REPO` of `SUPABASE_SERVICE_ROLE_KEY` ontbreekt, slaat de
storage-backup zichzelf over (melding in de run).

## Groei in de gaten houden

- Database-dumps: ~6 MB per dag (december 2026). De git-historie bewaart
  alles, dus de backup-repo groeit met ruim 2 GB per jaar. Boven ~1 GB
  is het tijd om de historie op te schonen of te archiveren.
- Storage: alleen écht gewijzigde bestanden kosten extra ruimte (dezelfde
  inhoud wordt door git maar één keer opgeslagen). De workflow waarschuwt
  boven 1 GB. Bestanden > 95 MB worden overgeslagen (GitHub-limiet) met een
  waarschuwing.
