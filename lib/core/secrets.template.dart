// Copy to secrets.local.dart and fill in. secrets.local.dart is gitignored
// and never committed - the app degrades to local-only metadata without it.
const lastFmApiKey = 'PASTE_KEY_HERE';
// Free personal key from https://fanart.tv/get-an-api-key - feeds true
// artist wordmarks (HD ClearLogo). Empty = display-font fallback names.
const fanartApiKey = 'PASTE_KEY_HERE';
// Free key from https://www.theaudiodb.com (signup -> API section) -
// second wordmark source (strLogo). Empty = lane stays quiet.
const audioDbApiKey = 'PASTE_KEY_HERE';
// Free key from https://getsongbpm.com/api (free tier: 3,000 req/hr,
// backlink to getsongbpm.com required in the store listing) - feeds
// tempo + key_of + open_key for harmonic ordering. Empty = lane stays
// quiet; embedded tags still resolve where present.
const getSongBpmApiKey = 'PASTE_KEY_HERE';
// Discogs personal access token (https://www.discogs.com/settings/developers
// -> Generate token). Unauthenticated use ends Dec 2026, so this lane
// needs a token: bios, portraits, release facts, label art. The app
// also accepts a token pasted in Settings, which wins over this one
// and is the right path for anyone building from source.
const discogsToken = 'PASTE_KEY_HERE';
// Optional: the OAuth consumer pair (same Developer Settings page).
// Only needed for on-behalf-of-user flows we do not use yet.
const discogsConsumerKey = 'PASTE_KEY_HERE';
const discogsConsumerSecret = 'PASTE_KEY_HERE';
// Genius client access token (https://genius.com/api-clients) - feeds
// per-line annotations in the player. Empty = lane stays quiet.
const geniusAccessToken = 'PASTE_KEY_HERE';
