# Kaaryab: go live today (free)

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
5. Open **SQL Editor** and start a new query.
6. Open `supabase-setup.sql` from this folder. On the **last line**, replace `YOUR-EMAIL@example.com` with your email.
7. Paste the whole file into the editor and press **Run**. It should finish with “Success”.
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
2. Name it `کاریاب Kaaryab`.
   - Use `icons/icon-512.png` as the picture.
   - Description: کار نزدیک شما در کابل. رایگان و بدون واسطه. هرگز برای کار پول ندهید.
3. Open the channel info, tap **Share link**, and copy the link.
4. Paste the link into `whatsappChannel` in `index.html`, the same way as Part C, and commit. A “Follow on WhatsApp” box then appears in the app.
5. Each day, in the team view, press **Copy for WhatsApp** on each checked job and paste it into the channel.

**Facebook page**
1. Create a page named **کاریاب - Kaaryab** with the category **Community service** or **Non-profit organisation**.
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
- On Android, the live site shows an **“Install”** button. It puts Kaaryab on the home screen like an app.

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
| `supabase-setup.sql` | The database and its privacy rules, tested and safe to re-run |
| `sw.js`, `manifest.webmanifest`, `icons/`, `fonts/` | Let the app install on phones and work on weak connections, with the Vazirmatn font |
| `og-image.png` | The picture shown when the link is shared |
| `TRANSLATION-REVIEW.md` | Every Farsi and Pashto line, for native speakers to check |
| `AUDIO-RECORDING-LIST.md` | What to record for read-aloud |
