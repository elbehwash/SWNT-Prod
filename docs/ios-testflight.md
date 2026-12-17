# Putting SWNTQ on iPhones (TestFlight)

Apple only installs apps signed by a paid developer account, so the iPhone app goes through TestFlight.
The build itself is automated: `.github/workflows/ios-testflight.yml` builds the SWNTQ Demo app on a Mac runner
and uploads it once the secrets below exist.

## What the company provides

1. **D-U-N-S number** for SWNTQ (free from Dun & Bradstreet through Apple's lookup page; can take up to ~2 weeks in Egypt).
2. **Apple Developer Program, as an organization** (developer.apple.com/programs/enroll), USD 99 a year,
   enrolled by someone with authority to sign for the company, with the D-U-N-S number, a company website and email domain.
3. **App record in App Store Connect**: My Apps > + > New App, platform iOS, name "SWNTQ Demo",
   bundle ID `com.swntq.demo` (register it first under Certificates, Identifiers & Profiles > Identifiers), SKU `swntq-demo`.
   Later, the real apps use `com.swntq.customer` and `com.swntq.business`.
4. **App Store Connect API key**: Users and Access > Integrations > App Store Connect API > generate a key with the
   App Manager role. Note the Key ID and Issuer ID, download the .p8 file (only downloadable once).
5. **Team ID**: developer.apple.com > Account > Membership details.
6. Add four repository secrets in GitHub (Settings > Secrets and variables > Actions):
   `APPLE_TEAM_ID`, `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY` (the .p8 file's text).

## Then

- Run the "iOS TestFlight" workflow (Actions tab > Run workflow). Each run uploads a new build.
- In App Store Connect > TestFlight, add testers by email (internal testers: up to 100 team members, no review;
  external testers: up to 10,000, first build needs a short Apple beta review).
- Testers install Apple's TestFlight app and accept the invite.
