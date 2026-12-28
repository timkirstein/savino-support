import { hasAnalyticsConsent, onConsentAccepted } from "./cookie-consent.js";

// Google Ads conversion tracking (Search-1 campaign) — "Utgående klick" /
// "Klick på nedladdningsknapp" conversion action, savino.no.
const AW_ID = "AW-18395465832";
const CONVERSION_LABEL = "AW-18395465832/V2VJCLzNruUcEOiQ0sNE";
// Gavekort-konverteringer (Savino gavekort klikk).
const GIFT_CLICK_LABEL = "AW-18395465832/d-BHCPvL_p0dEOiQ0sNE";
// Google Analytics 4, webbflödet "savino.no" (sidvisningar för hela sajten).
const GA4_ID = "G-DL1VQBBGHM";

/**
 * Consent Mode v2 state object. Before "Godta", every signal is "denied" —
 * gtag.js still loads and fires, but sends only a cookieless, non-identifying
 * ping that Google Ads can use for conversion modeling instead of dropping
 * the event entirely (which is what happened before this: the tag never
 * loaded at all for a non-consenting visitor, so 0 signal ever reached
 * Google Ads for anyone who clicked "Last ned" without first clicking
 * "Godta" on the cookie banner).
 */
function consentState(granted) {
  return {
    ad_storage: granted ? "granted" : "denied",
    ad_user_data: granted ? "granted" : "denied",
    ad_personalization: granted ? "granted" : "denied",
    analytics_storage: granted ? "granted" : "denied",
  };
}

/** Loads gtag.js and configures the Google Ads tag. Runs for every visitor, consenting or not — see consentState() above. */
function bootstrapGoogleAds() {
  if (typeof window === "undefined") return;

  window.dataLayer = window.dataLayer || [];
  // Måste skicka `arguments`-objektet: gtag.js ignorerar kommandon som läggs
  // i dataLayer som en vanlig array, och då skickas ingenting alls.
  function gtag() {
    window.dataLayer.push(arguments);
  }
  // Firebase (ref-tracking.js) kan ha hunnit skapa window.gtag först. Behåll
  // den i så fall: båda skriver till samma dataLayer.
  window.gtag = window.gtag || gtag;

  // Must be set before the tag script loads and before any config/event call.
  gtag("consent", "default", consentState(hasAnalyticsConsent()));

  const script = document.createElement("script");
  script.async = true;
  script.src = `https://www.googletagmanager.com/gtag/js?id=${AW_ID}`;
  document.head.appendChild(script);

  gtag("js", new Date());
  gtag("config", AW_ID);
}

let ga4Started = false;

/** Startar sidvisningsmätningen i GA4. Körs bara när besökaren har godkänt cookies. */
function startGa4() {
  if (ga4Started || !window.gtag) return;
  ga4Started = true;
  window.gtag("config", GA4_ID);
}

/** Delegated click listener for every "Last ned"-button on the site — mirrors meta-pixel.js's download_click. */
function attachDownloadClickTracking() {
  document.addEventListener("click", (event) => {
    if (event.target.closest('[data-track="giftcard_checkout_click"]') && window.gtag) {
      window.gtag("event", "conversion", {
        send_to: GIFT_CLICK_LABEL,
        value: 1.0,
        currency: "NOK",
      });
    }

    const target = event.target.closest('[data-track="download_click"]');
    if (!target || !window.gtag) return;

    // No consent check here on purpose: gtag.js itself respects whatever
    // consent state was set via consentState() above, sending either a full
    // conversion event (granted) or a modeled, cookieless ping (denied).
    window.gtag("event", "conversion", {
      send_to: CONVERSION_LABEL,
      value: 1.0,
      currency: "NOK",
    });
  });
}

function init() {
  attachDownloadClickTracking();
  bootstrapGoogleAds();
  if (hasAnalyticsConsent()) startGa4();

  onConsentAccepted(() => {
    window.gtag?.("consent", "update", consentState(true));
    startGa4();
  });
}

init();
