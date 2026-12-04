# Kara (کارا): setup, updates and launch guide

The app is hosted on **GitHub Pages** and its data is stored in **Supabase**. Both are free. Plan for about 45 minutes.

| Part | What you do | Time |
|---|---|---|
| A | Create the database | 10 min |
| B | Put the app on GitHub and switch on Pages | 10 min |
| C | Connect the app to the database | 5 min |
| D | Test everything yourself | 10 min |
| E | Set up the WhatsApp channel and Facebook page | 10 min |

---

## A. Create the database (Supabase)

1. Go to **supabase.com** and sign in.
   - Create a **new project** just for this app.
   - The free plan only allows a few active projects. If you’re at the limit, pause one you don’t use.
2. Name the project `kaaryab` and save the database password somewhere safe.
3. For the region, pick **Frankfurt (EU Central)**. You’re based in the UK, and EU storage keeps UK data-protection rules simple.
4. Wait until the project has finished setting up.
5. You don't paste any database code. GitHub creates and updates the database for you once you've done the **one-time setup for automatic updates** below.
6. Once GitHub's first run has finished with a green tick, open **SQL Editor** and run this one line with your email. It makes you the owner:
   `insert into public.admins (email, role) values ('YOUR-EMAIL', 'owner') on conflict (email) do update set role = 'owner';`
7. (Removed: no more pasting long scripts.)
8. Open **Authentication**, then **Users**, and **add a user** with that same email and a strong password. Tick “auto-confirm” if it’s offered.
9. In Authentication, find **“Allow new users to sign up”** and turn it **off**. This keeps the team view private.
10. Open **Project Settings**, then **API Keys**. Copy and keep two things:
    - the **Project URL**, which looks like `https://abcdefgh.supabase.co`
    - the **Publishable key** (older projects call it the “anon public” key)

    Never use the **secret** or **service_role** key.

## B. Put the app on GitHub and switch on Pages

**Recommended: create a free GitHub organization for the project.** It has four advantages:
- It gives a clean address: `kaaryab.github.io`.
- It keeps the app separate from your personal projects.
- You can add teammates later.
- You can publish to Google Play later without buying a web domain.

1. Click your profile picture, then **Your organizations**, then **New organization**, and choose the **Free** plan.
2. Name the organization `kaaryab`. If that’s taken, try `kaaryab-af` or `kaaryabapp`.
   - Use your email as the contact email.
   - Under “belongs to”, choose **My personal account**.
   - Skip inviting members.
3. In the new organization, click **New repository**.
   - Name it exactly **`<organization-name>.github.io`**, for example `kaaryab.github.io`.
   - Make it **Public** and tick **Add a README file**.
   - Click **Create repository**.
4. On your computer, unzip `kaaryab.zip` and open the `kaaryab` folder.
5. In the repository, choose **Add file**, then **Upload files**.
   - Drag **everything inside** the folder onto the page. Drag the contents, not the folder itself.
   - Press **Commit changes**.
6. Check the file list.
   - `index.html` should sit at the top level, next to the `icons` and `fonts` folders.
   - Look for a file called `.nojekyll`. Computers often hide files that start with a dot. If it’s missing, choose **Add file**, then **Create new file**, name it `.nojekyll`, leave it empty, and press **Commit changes**. This file tells GitHub to serve your files exactly as they are, and the Google Play step needs it later.
7. Go to **Settings**, then **Pages**.
   - Choose **Deploy from a branch**, branch **main**, folder **/ (root)**, then **Save**. It may already be set.
8. Wait 1 to 2 minutes, then press **Visit site**. Your address is `https://kaaryab.github.io/`, or whatever organization name you chose.

**Without an organization:** a repository called `kaaryab` in your personal account also works, at `https://YOUR-USERNAME.github.io/kaaryab/`. For Google Play later, you would then need either your own domain or an extra file in your personal `YOUR-USERNAME.github.io` repository.

## C. Connect the app to the database

1. In the repository, open `index.html` and click the **pencil** to edit it.
2. Near the top of the script, find `CONFIG` and fill in:
   ```
   supabaseUrl: 'https://abcdefgh.supabase.co',
   supabaseKey: 'sb_publishable_...',
   supportPhone: '',      // add an Afghan help number when someone can answer it
   whatsappChannel: '',   // add after Part E
   ```
3. Find the line `<meta property="og:image" content="og-image.png">`. Change it to your full address, for example `https://kaaryab.github.io/og-image.png`. This gives your link a proper picture when shared on Facebook and WhatsApp.
4. Press **Commit changes**. The site updates within a minute or two. Reload it twice so the phone picks up the new version.

The yellow “demo” bar disappears once the app is connected.

## D. Test everything yourself

Do this on your phone, using a real Afghan-format number like `07xx xxx xxx`. A friend’s number works, with their permission.

1. **Post a job.** It should appear under Jobs.
2. **Register as a worker** with a different number.
3. **Report** your test job.
4. **Close your job.** On the home page, “Your jobs” asks whether you found workers. Answer it, and the job should disappear.
5. Open `.../kaaryab/#admin` and **sign in** with the email and password from Part A, step 8. Check that you can see:
   - the jobs
   - the worker
   - the report
   - what the employer answered, in the Numbers tab
6. Try **Find workers**, **Offered**, **Copy for WhatsApp**, and the **CSV** downloads.
7. Clean up: **delete** the test worker in the Workers tab. Closed test jobs don’t show publicly.

## E. WhatsApp channel and Facebook page

**WhatsApp channel**
1. In WhatsApp, open **Updates**, press **+**, then **New channel**.
2. Name it `کارا Kara`.
   - Use `icons/icon-512.png` as the picture.
   - Description: کار نزدیک شما در کابل. رایگان و بدون واسطه. هرگز برای کار پول ندهید.
3. Open the channel info, tap **Share link**, and copy the link.
4. Paste the link into `whatsappChannel` in `index.html`, the same way as Part C, and commit. A “Follow on WhatsApp” box then appears in the app.
5. Each day, in the team view, press **Copy for WhatsApp** on each checked job and paste it into the channel.

**Facebook page**
1. Create a page named **کارا - Kara** with the category **Community service** or **Non-profit organisation**.
2. Set `icons/icon-512.png` as the profile picture and `og-image.png` as the cover.
3. Add your site address as the website, then publish a first post with the link.

---

## Before you promote publicly

- [ ] **Farsi:** a native speaker has checked every Farsi line in `TRANSLATION-REVIEW.md`.
- [ ] **Pashto:** a native speaker has checked every Pashto line.
- [ ] **Areas:** someone who knows Kabul has checked the list of areas and added the chowks people actually use.
- [ ] **Daily check:** someone checks new jobs every day. You can do this from London: open `#admin`, call or WhatsApp the employer, then tap **Mark checked**.
- [ ] **Help number:** someone answers the help number, if you’ve added one.

**A safe order:**
1. Today: friends and family in Kabul try the app.
2. This week: fix whatever confused them.
3. Then: start posters, the WhatsApp channel, and Facebook ads.

## F. App stores (later)

**Android (Google Play)**
- **Cost:** $25, once.
- **How:** paste your site address into PWABuilder (pwabuilder.com), which builds the Android app for free. You then upload a small file, `.well-known/assetlinks.json`, to the repository so Android trusts the app.
- **Personal accounts:** you must run a 14-day test with 12 testers before the app can go public.
- **Updates:** once the app is in the store, it always shows the live website, so you never need to re-submit it for updates.

**iPhone (App Store)**
- **Cost:** $99 a year. You also need a Mac, and apps that are mainly a website are often rejected.
- **Fee waiver:** Apple waives the fee only for registered non-profit organisations, not individuals.
- **Advice:** skip it for now. iPhone users can open the website and choose **Share**, then **Add to Home Screen**.

**Free for everyone, today**
- On Android, the live site shows an **“Install”** button. It puts the app on the home screen like an app.

## How updates work (automatic)

**Every update is one upload.** When Claude sends you a new package:
1. Unzip it.
2. On GitHub, choose **Add file → Upload files**, drag in everything inside the folder, and press **Commit changes**.

GitHub then does two things by itself:
- It republishes the website, in about 1 to 2 minutes.
- If the package changed `database/schema.sql`, it updates the database. You can watch this in the **Actions** tab. A green tick means done, and a red cross means nothing was changed. If you see a red cross, send Claude a screenshot.

Database updates are **all or nothing**: if anything goes wrong, the database stays exactly as it was. You can also run the update by hand: open **Actions → Update database → Run workflow**.

## One-time setup for automatic updates (about 5 minutes)

1. **Get the connection address.** In Supabase, click **Connect** at the top of your project. Choose **Session pooler**, because GitHub can't use the "Direct connection". Copy the address that starts with `postgresql://`.
2. **Add your password.** Replace `[YOUR-PASSWORD]` in that address with your database password.
   - If you don't have the password, reset it under **Project Settings → Database → Reset database password**.
   - Use only letters and numbers, so the address doesn't break.
3. **Save it as a secret on GitHub.** In your repository, open **Settings → Secrets and variables → Actions → New repository secret**.
   - Name: `SUPABASE_DB_URL`
   - Value: the full address
   - Press **Add secret**.
4. **Run it once by hand.** Open **Actions → Update database → Run workflow**. A green tick means it's connected.

**Keep it safe:**
- This secret is encrypted. Nobody can read it back, not even you, and it never appears in your public files or in the logs.
- Only give **write** access to the repository to people you trust completely, because anyone who can change the files can use the secret.

## Settings at the top of `index.html`

| Setting | What it does |
|---|---|
| `appName` | The app's name in Farsi, Pashto and English. Change it here and the whole app follows. |
| `supportPhone` | The Afghan help number your team answers. It appears on the Support page. |
| `contactEmail` | The official business email, e.g. info@yourdomain. It appears on the Support page. |
| `whatsappChannel`, `facebook`, `instagram`, `telegram` | Full links to your pages. Each one appears on the Support page once you fill it in. |

## How pay works

- **No hard minimum.** Research from online job platforms shows a forced minimum leads to fewer jobs being posted. In Kabul, where there are far more workers than jobs, that would hurt the weakest workers most.
- **A fair-pay guide instead.** The form shows the usual daily pay for each kind of work. At first this is the national average from WFP market reports (about 300 afghani unskilled, 650 skilled). Once the app has 10 or more jobs of that kind in the last 30 days, it switches to its own typical (middle) pay.
- **A gentle warning, not a block.** An offer more than 20% below the usual pay gets a warning, but it can still be posted.
- **A "Fair pay" badge** goes on jobs that pay at or above the usual rate.

## Team roles

There are two kinds of team login:
- **Owner (you):** everything.
- **Team member:** the daily work. They can check, fill, remove and reopen jobs, see and call workers, record offers, pause workers, and block scam numbers. They **cannot** delete workers, unblock numbers, delete reports, download data files, or change who is on the team. The database itself enforces this, not just the buttons.

**Adding a team member (owner only):**
1. In Supabase, go to **Authentication → Users → Add user**. Enter their email and a password, and tick **Auto Confirm User**.
2. In the **SQL Editor**, run this line with their email:
   `insert into public.admins (email, role) values ('THEIR-EMAIL', 'team') on conflict (email) do update set role = 'team';`
3. Send them `https://kaaryab.github.io/#admin`. Send the password separately, not in the same message.

**Removing a team member:** run `delete from public.admins where email = 'THEIR-EMAIL';` and delete their user under Authentication → Users.


## Read-aloud

`AUDIO-RECORDING-LIST.md` lists 92 short lines per language. Once a native speaker records them, a 🔊 button reads jobs aloud for people who can’t read well. Send the recordings to Claude to cut them into clips and set them up.

## Good to know

- **Who sees what:**
  - Job posts, including the employer’s phone, are public. Employers are told this before posting.
  - Worker phone numbers are private. Only your team sees them, and the CSV warns you to keep that file safe.
- **Protections already in place:**
  - Each number can post at most 5 jobs a day.
  - Blocked numbers can’t post at all.
  - Reports are rate-limited.
  - Old jobs disappear on their own.
  - Only the employer’s own phone can close their job.
- **Free plan pause:** A free Supabase project may pause after about a week with no use. If that happens, press **Restore** in Supabase. Daily use keeps it awake.
- **Updating the app:** Edit or upload files on GitHub, and the site updates in a minute or two.

## Files

| File | What it is |
|---|---|
| `index.html` | The whole app. Settings are at the top. |
| `database/schema.sql` | The whole database and its privacy rules. GitHub applies it automatically, all or nothing. |
| `.github/workflows/database.yml` | The automatic database update |
| `sw.js`, `manifest.webmanifest`, `icons/`, `fonts/` | Let the app install on phones and work on weak connections, with the Vazirmatn font |
| `og-image.png` | The picture shown when the link is shared |
| `TRANSLATION-REVIEW.md` | Every Farsi and Pashto line, for native speakers to check |
| `AUDIO-RECORDING-LIST.md` | What to record for read-aloud |


## Version 4 (December 2026): new look

- **Logo:** the final logo (the K with the handshake and the upward arrow, and KARA | کارا), from KARA-Logo-Vector.svg. The app draws it from the vector, so it stays sharp and turns white in dark mode. The `logo/` folder has: kara-logo.svg (full logo), kara-mark.svg and kara-mark-white.svg (the K alone), kara-wordmark.svg (KARA | کارا), kara-profile-1080.png (profile picture for Facebook, WhatsApp and Instagram, safe in a circle), and kara-logo-white.png / kara-logo-transparent.png (high resolution, for documents and printing).
- **Look:** black and white, with saffron only where people act (Call, new-job badges, the fair-pay line). Dark mode follows the phone.
- **Type:** Noto Kufi Arabic for headlines (fonts/notokufi-800.woff2, 40 KB, covers every Pashto letter), Vazirmatn for text.
- **Icons:** one set of line icons replaces emoji in the app. Shared WhatsApp messages keep emoji on purpose.
- **Motion:** screens slide in from the reading side where the browser supports it (Chrome for Android, Safari on iPhone, Samsung Internet), a hand-drawn underline on the home headline, grey placeholders while jobs load, buttons press down when tapped. All of it switches off when the phone asks for less motion.
- **Posting a job:** now 3 short steps (what and how many, where and when, pay and contact) with Back and Continue. Answers are kept when going back.
- **Jobs list:** shows how many jobs are open and can sort by newest or highest pay.
- **Disclaimer:** the footer and Support page say the app only connects people; they agree the work and pay themselves.

No database change is needed for version 4.


## Your domain: karajobs.org

- The app lives at **https://karajobs.org**. The old kaaryab.github.io address forwards to it.
- The **CNAME** file in this folder holds `karajobs.org`. Keep it in every upload; if it is deleted, the site falls back to the GitHub address.
- Domain, DNS and email forwarding are in the **Kara Cloudflare account** (karajobs.admin@gmail.com). DNS records for the website are 4 A records for `@` (185.199.108.153, .109, .110, .111) and a `www` CNAME to kaaryab.github.io, all **DNS only**, plus the GitHub verification TXT record. Don't delete them, and don't switch them to proxied.
- The domain renews automatically each year (about $11.20). Keep a valid card on the Cloudflare account.


## Version 5 (December 2026): approximate map, white layout, contacts

- **Map (optional for employers):** when posting, step 2 offers "Mark it roughly on the map". The employer moves the map under a pin or taps "My location". Workers see a soft circle of about 500 m, never an exact spot: the phone blurs the mark, and the database blurs it again before saving, so an exact position is never stored. Only positions in Kabul province are accepted.
- **Map technology:** Leaflet 1.9.4 (free, open source, in `vendor/leaflet/`, licence included) with OpenStreetMap map pictures (free, no key, credited on every map). The map loads only when someone taps it, to save people's data. If Kara ever grows very large, the map pictures can be switched to another free or paid provider by changing one line (`MAPCFG.tiles`).
- **Always white:** the app stays white with black text even when a phone is in dark mode.
- **Contacts:** support@karajobs.org and Instagram (karajobs_af) appear on the Support page. Add the Facebook Page link and WhatsApp details in `CONFIG` when ready.
- **Test page:** `karajobs.org/test.html` runs the same app with sample data only, hidden from search engines, and keeps its own storage, so it never mixes with the live app. Try changes there first.
- **Database:** adds two columns (`approx_lat`, `approx_lng`), a Kabul-only check and a blurring rule. Applied automatically by the "Update database" action.


## Version 5.1 (4 December 2026): new employers checked first, privacy page

- **New employers are checked first.** The first job from a number Kara has never checked is saved but hidden. The employer sees "Received! Our team will call you". In the team view it appears under **To check** as "Hidden until checked (new number)". After a call, tap **Checked: show this job**: the job goes public, and that number's next jobs go live straight away. Verified companies are never held. Held jobs can't be seen in the list, and their number can't be revealed. The database enforces all of this, and nobody can skip it from outside.
- **Report "dangerous or unsafe work"**, shown to the team as "unsafe-work report".
- **Privacy page:** `privacy.html` (Farsi, Pashto, English), linked from the footer, the last step of posting, and registration. It also serves as the privacy-policy link Google Play will ask for: https://karajobs.org/privacy.html
- **Facebook link:** paste the Page's full link into `facebook: ''` in `CONFIG` (near the top of index.html), or send it and it will be added.
- **Database:** adds the `held` column, the hold rule, the `my_job` check (an employer's phone can see its own job's code and status with its secret key), the new report reason, and removes outside access to the automatic rules (Security Advisor tidy-up).


## Version 6 (4 December 2026): two-sided, employers can find workers

- **Workers tab («کارگرها»):** anyone can browse workers ready for work, filtered by kind of work and area. The list shows name, kinds of work, area and last activity, never phone numbers. Tapping «نمایش شماره» shows one number at a time, with limits (20 an hour and 60 a day per phone, 300 an hour per internet connection), and **every view is recorded** for the team.
- **Registration choice:** "Employers and Kara's team" (default) or "Only Kara's team". Team-only workers never appear publicly, and the team can't make them public. Only the worker can.
- **The worker's own phone:** a "Your worker profile" panel on the home page to keep the profile active ("Still looking for work"), hide or show it, or delete the registration (two taps). Profiles leave the list after 30 days without activity. Registrations made by a helper are managed by the team.
- **Team view → Workers:** each worker shows "Public" or "Team only" and how many times their number was viewed in 14 days (amber at 15+). **Hide from public** stops misuse at once; **Pause** hides from everyone.
- **Fair turns:** workers whose numbers haven't been viewed recently appear first.
- **Database:** new columns on workers (listed, owner_token, last_active, last_viewed_at), the worker_reveals table (team-only), and the functions register_worker2, list_workers, worker_contact, my_worker, update_my_worker and delete_my_worker. The old register_worker still works and registers team-only.
- **Privacy page** updated in all three languages.
