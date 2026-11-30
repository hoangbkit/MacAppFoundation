# Changelog

All notable changes to MacAppFoundation will be documented in this file.

## 1.9.1 - 2026-11-30

### Added

- Added optional `PurchaseFeature.paywallTitle` so apps can keep neutral feature names in `title` for comparison tables while optionally overriding the headline used by `ProPaywallFeature` / `ProPaywallView`.

### Changed

- Moved persisted `AppAnalyticsClient` installation IDs from Keychain to `UserDefaults` (`"\(stateStorageKey).installation"`), eliminating legacy Keychain access prompts for analytics.
- Migrated Commerce's opt-in offline entitlement cache (`KeychainVerifiedEntitlementStore`) to the macOS Data Protection Keychain (`kSecUseDataProtectionKeychain: true`) as an `actor` off `@MainActor`, with non-synchronizable items and an internal bundle-ID-derived Keychain service (`"\(bundleID).MacAppFoundation.verified-entitlements"`).
- Deprecated `AppAnalyticsConfiguration.keychainService` and `VerifiedEntitlementCachePolicy.keychainService` (and their `keychainService:` initializer parameters) for source compatibility; custom values are ignored.

### Fixed

- Prevented macOS Keychain ACL permission alerts when running Debug, TestFlight, and Production builds of the same app on the same machine.
- Preserved and logged Keychain `OSStatus` codes on offline entitlement store failures, handled `errSecDuplicateItem` races on insert, refreshed `kSecAttrAccessible` on Keychain updates, and guarded against missing bundle identifiers when building entitlement context.

## Unreleased

### Added

- Added `AppAnalyticsClient.setEnabled(_:)` and `AppAnalyticsClient.isEnabled` for runtime analytics opt-in/opt-out without recreating or reinstalling the client. Disabling takes effect immediately, fences off in-flight writes and uploads, performs no final upload, clears pending local analytics state, and preserves the installation identity.
- Added `AppAnalyticsStorageMode` (`.persisted` default and `.inMemory`) and `InMemoryAppAnalyticsStateStore` so apps can keep the installation ID and daily counters entirely in memory for the lifetime of a single `AppAnalyticsClient` instance without touching Keychain or `UserDefaults`.
- Added a user-facing analytics On/Off toggle in `DemoSettingsView` and Developer Tools Analytics inspector controls for switching storage modes (`Persisted` / `In Memory`), sending a test event, and flushing immediately.
- `.managesAnalytics` now shares its optional app-scoped analytics client with MacAppFoundation-owned descendant views.
- `ProPaywallView` automatically records bounded paywall, purchase, restore, and offer-code funnel events when analytics is available, while remaining fully functional and silent when analytics is not configured.
- Added opt-in offline-safe entitlement persistence with `PurchaseConfiguration.offlineEntitlements`.
- Added `PurchaseAccessState` to distinguish live StoreKit entitlement state from effective app authorization.
- Persist previously verified entitlement records in Keychain with bundle, StoreKit environment, and `appTransactionID` scoping.
- Persist the last verified StoreKit account identity separately from entitlement state, including Free accounts, so offline relaunches do not reuse another Apple Account's paid cache.
- Added offline continuity rules for directly purchased Lifetime products, bounded subscriptions, Billing Grace Period, Family Sharing, and wall-clock rollback protection.
- Added support for historical entitlement product IDs that are no longer part of the current sellable catalog.

### Changed

- Shortened `AppAnalyticsConfiguration` default `uploadInterval` from 5 minutes to 20 seconds (`AppAnalyticsConfiguration.defaultUploadInterval`).
- `hasPro` now follows effective access when offline entitlement persistence is enabled, while `entitlementState` continues to expose the live StoreKit result.
- Product catalog availability and entitlement authorization are handled independently, so pricing/catalog failures do not revoke previously verified access.
- Effective purchase access is now binary Free/Pro; Pro gates, the Plan pane, and compact Pro controls use Free as the safe placeholder while verification continues.
- Entitlement retry scheduling is independent from effective access, so unavailable or unsafe StoreKit verification can retry in the background while the app remains safely Free.

### Fixed

- Restore System themes deterministically after Light/Dark theme changes or Pro previews by synchronizing app-wide AppKit appearance before resolving the System backing palette.
- Prevent a verified Free Apple Account from falling back to a previously paid account's cached entitlement during an offline relaunch.
- Preserve a previously verified directly purchased Lifetime entitlement when `Transaction.latest(for:)` unexpectedly returns no transaction; only explicit verified revocation/refund invalidates the cache.


## 1.2.0 - 2026-09-24

### Fixed

- Preserve Pro access during StoreKit Billing Grace Period by treating `Transaction.currentEntitlements` as authoritative instead of independently expiring returned transactions.
- Keep Lifetime as the primary displayed plan when Lifetime and a recurring subscription are both active.
- Keep subscription management available when a recurring subscription remains active alongside Lifetime access.
- Prevent duplicate purchase attempts while a StoreKit purchase is pending approval.
- Keep unrelated transaction updates from clearing the pending state of another product.
- Limit StoreKit transaction observation to products that actually grant Pro, leaving non-Pro catalog transactions for their owning subsystem.
- Refresh Pro entitlement state when StoreKit subscription status changes, so grace-period, billing-retry, expiration, and revocation transitions are reflected while the app remains open.

### Changed

- Added a separate active recurring-subscription lookup so plan display and subscription-management state are represented independently.
- Clarified the `PurchaseServing.currentEntitlements()` contract: returned records are already considered current by the backing store.
- Transaction update streams now identify the updated product so pending purchases are resolved only by their matching StoreKit transaction.
- Pro paywalls now refresh StoreKit product metadata and introductory-offer eligibility on presentation while keeping cached plans visible if the refresh fails.
- Pro paywalls now dismiss their current presentation automatically after a successful purchase or restore, while still invoking the optional callbacks first.
- Introductory-offer copy is less repetitive by leaving renewal policy to the shared legal disclosure below the purchase button.
- Added `MacAppFullSizeWindow`, a reusable scene wrapper for the hidden-titlebar, full-size-content window chrome used by the demo paywall.
- The demo Settings scene now uses a native SwiftUI `Settings` window with a top `TabView`, while reusing MAF's Appearance and Plan views.
- The reusable Plan pane now lets active subscribers reopen available plans, keeps App Store subscription management available when relevant, and exposes Restore Purchases without changing the existing plan-card design.
- The compact title-bar ProPlanButton now supports a configurable height while preserving its existing 24pt default.
- Analytics automatic uploads now run off the tracking critical path, serialize network uploads, and merge completion into the latest local state so a slow or unavailable server cannot overwrite events recorded while a request is in flight.
