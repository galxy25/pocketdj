import Foundation

/// Backend endpoints — identical to the ones the PWA uses, so web and native
/// stay in sync. The catalog + art are origin-relative on the web (served by
/// CloudFront); here we resolve those relative paths against `catalogBase`.
enum Config {
    enum Environment { case dev, prod }

    /// Ships as `.prod` so release/TestFlight builds point at the production CloudFront
    /// distribution. Flip to `.dev` locally to develop against the dev distribution.
    static var environment: Environment = .prod

    /// The live endpoint resolver (docs/design/remote-endpoints.md). EVERY account-bound base
    /// below reads it at call time, so a remotely-fetched config (blue ↔ green AWS account flip)
    /// applies to the next request without an app release. Tests swap this to prove call sites
    /// follow the resolver; production never reassigns it.
    static var endpoints: EndpointResolver = .shared

    /// CloudFront site that serves `current-index.json` and `/art/…`.
    static var catalogBase: URL {
        switch environment {
        case .dev:  return endpoints.url(.catalogBaseDev)
        case .prod: return endpoints.url(.catalogBase)
        }
    }

    /// Public S3 rips bucket: `rips/manifest.json` + `rips/<songId>.mp3`.
    static var ripsBase: URL { endpoints.url(.ripsBase) }

    /// Private diag-log bucket (DiagLog's SigV4 PutObject target).
    static var diagLogsBase: URL { endpoints.url(.diagLogsBase) }

    /// First-party Apple Music PLAYLIST-SYNC endpoint (WS2) — the AWS API Gateway HTTP API in front
    /// of the `pocketdj-am-playlist-sync` Lambda, replacing the iMac/Tailscale `/am-sync` path.
    /// Unlike the rip/jukebox servers (user-configured, seeded blank), this is a fixed FIRST-PARTY
    /// cloud endpoint, so it ships seeded. `GET /musickit-token`, `POST /pull`, `POST /push`. The
    /// per-user Music-User-Token is minted on-device and sent per call (never stored server-side).
    static var amPlaylistSyncBase: URL { endpoints.url(.amPlaylistSyncBase) }

    /// First-party PocketDJ RECOMMENDATION-ENGINE endpoint — API Gateway HTTP API in front of the
    /// `pocketdj-rec-engine` Lambda (scripts/lambda/rec-engine). Only used while the Settings toggle
    /// "Use PocketDJ Recommendation Engine" is ON (default OFF); nothing is sent otherwise.
    static var recEngineBase: URL { endpoints.url(.recEngineBase) }

    /// LISTENING-POCKETS endpoint — the `pocketdj-listening-pockets` Lambda is mounted at
    /// `/pockets` on the SAME HTTP API as the rec engine, so by default this is an alias, not a
    /// second host (the remote doc may split it out; absent, it derives from `recEngineBase`).
    /// Same consent (rec engine ON + "Find my listening pockets" ON) and the same bearer key.
    static var listeningPocketsBase: URL { endpoints.url(.listeningPocketsBase) }

    /// YouTube search Lambda (docs/design/youtube-source.md); nil until the endpoint doc carries it, and then
    /// YouTube search uses YouTube's own web search page instead.
    static var youtubeSearchBase: URL? { endpoints.config.urlIfPresent(.youtubeSearchBase) }

    /// ENROLLMENT SECRET for the recommendation engine (`REC_ENROLL_SECRET` on the Lambda,
    /// sent as `X-PocketDJ-Enroll`). The server requires it to CREATE a profile's state object
    /// and accepts it in place of a mismatched key on `DELETE /state`; an already-enrolled
    /// profile uploads with its own bearer key alone.
    ///
    /// **This is a capability token, not a per-user credential.** It ships inside the binary,
    /// so anyone who extracts it can enroll profiles — a deliberate single-user tradeoff that
    /// closes the previous hole (ANY bearer + ANY profile header could mint a fresh state
    /// object in a bucket with no lifecycle expiry, i.e. an unbounded open write endpoint).
    /// #TOUPDATE when PocketDJ stops being a one-user service: replace this with a real
    /// per-user identity (Sign in with Apple / CloudKit-verified user record) minting a
    /// per-profile token server-side, and drop the header. Rotating it = redeploy the Lambda
    /// with a new `REC_ENROLL_SECRET` and ship a build with the new constant here.
    static let recEngineEnrollSecret = "108fe53e75eb4bcf5a6c1390ee756ea100d3fa4ae7d3194d"

    // Rip server (rip-on-demand + live HLS + Discover search) and Jukebox Hero session
    // broker: there is intentionally NO shipped default base URL for either. The app seeds
    // BOTH `SettingsData.default.ripServerURL` and `.jukeboxServerURL` blank, so `hasServer`
    // is honestly false out of the box and the server-dependent features show their existing
    // "No rip server configured" state until the user sets a URL in Settings. The previous
    // default was a personal machine on a personal Tailscale tailnet — an always-non-empty
    // URL that made every server affordance render ENABLED and then fail at request time
    // (a Guideline 2.1 loud-failure), and it shipped a personal hostname inside the binary.
    // #TOUPDATE: once a first-party PocketDJ cloud rip-server / jukebox endpoint exists, make
    // its public URL the seeded default here (and in SettingsData.default) instead of blank.

    /// The catalog index document (vinyl, the default source).
    static var indexURL: URL { catalogBase.appendingPathComponent("current-index.json") }

    /// Opt-in "Apple Music (Local)" source — the deployed Library.xml index.
    static var appleMusicIndexURL: URL { catalogBase.appendingPathComponent("apple-music-index.json") }
    static let appleMusicSourceName = "Apple Music (Local)"

    /// Opt-in "My Digital" source — raw on-disk/S3 audio files indexed + transcoded by
    /// `scripts/index-digital-files.mjs` (pre-ripped to the rips bucket, so they stream/burn
    /// with no rip step). Published alongside the other catalogs on CloudFront.
    static var digitalIndexURL: URL { catalogBase.appendingPathComponent("digital-index.json") }

    /// "Black artists only" credit list (docs/design/black-artists-only.md): the EXACT artist strings
    /// the research pipeline resolved black (eligible-black only). Published beside the indexes.
    static var blackArtistCreditsURL: URL { catalogBase.appendingPathComponent("black-artist-credits.json") }
    static let digitalSourceName = "My Digital"

    /// The OWNER allowlist for two-way Apple Music favorites — salted SHA-256 of the
    /// iCloud user-record name (see `OwnerIdentity`). **Ships EMPTY on purpose**: an empty
    /// set means nobody is the owner, so every install is favorites-local-only, which is
    /// the safe default. To enable it, read your hash from Settings ▸ Debug ▸ "Owner
    /// identity" and paste it below.
    ///
    /// Add BOTH environments' hashes. `CKContainer.userRecordID` is container-scoped, so
    /// the CloudKit Development and Production containers yield DIFFERENT values — with
    /// only the dev hash a TestFlight build silently falls back to local-only.
    static let ownerICloudHashes: Set<String> = [
        // Levi. Captured 2026-07-20 from Settings ▸ Debug ▸ Owner identity.
        // If two-way sync reads as OFF on some build, that build is talking to a CloudKit
        // container this hash didn't come from — capture that build's hash and add it here
        // too, rather than replacing this one. The Debug panel's "Favorites sync" line is
        // the check: it resolves to owner or it doesn't.
        "f9f6d08a986591dcf82e96d1155f73b37750ebaebb2f0e9e2c4854d2b3e53a2a",
    ]

    /// A NEW profile's starting favorites — a snapshot of the owner's APPLE MUSIC ♥,
    /// applied once (per `version`) on a tester's first run. Apple-Music-sourced ids only:
    /// the owner's vinyl / My Digital favorites are personal and never ship here.
    /// Produced by the owner-only "Export favorites seed" action in Settings ▸ Debug.
    static var favoritesSeedURL: URL { catalogBase.appendingPathComponent("favorites-seed.json") }

    /// ONLINE-search host config (`{ host, region, index }`), served by the same
    /// CloudFront. Read at launch so the aoss collection can be swapped (e.g. a
    /// scale-to-zero rebuild → new host) WITHOUT shipping a new client build.
    static var searchConfigURL: URL {
        environment == .dev ? catalogBase.appendingPathComponent("search-config.json")
                            : endpoints.url(.searchConfigURL)
    }

    /// Studio ▸ Instruments pack index (`{version, attribution, sharedBanks, packs}`),
    /// listing the downloadable SoundFont banks. Lives on the public rips bucket — the
    /// bucket policy only makes `rips/*` public, so packs MUST stay under that prefix.
    static var instrumentsIndexURL: URL { ripsBase.appendingPathComponent("rips/instruments/index.json") }

    /// Base for instrument-pack keys relative to the index (e.g. `banks/<file>.sf2` →
    /// `rips/instruments/banks/<file>.sf2`). Sibling of `instrumentsIndexURL`.
    static var instrumentsBase: URL { ripsBase.appendingPathComponent("rips/instruments") }

    /// Resolve an art URL that may be root-relative (`/art/<albumId>.jpg`, the
    /// mirrored thumbnail served by the same CloudFront) or already absolute
    /// (e.g. an iTunes `mzstatic` cover).
    static func artURL(_ raw: String) -> URL? {
        if raw.hasPrefix("/") {
            return URL(string: raw, relativeTo: catalogBase)?.absoluteURL
        }
        return URL(string: raw)
    }
}
