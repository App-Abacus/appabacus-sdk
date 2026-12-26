import Foundation
#if canImport(StoreKit)
import StoreKit
#endif

extension AppAbacus {
    /// The host supplies both decisions. Regional checks can only restrict reporting.
    public struct UsagePolicy: Sendable, Equatable {
        public enum Rule: Sendable {
            case optOutAllowed, optInRequired, unknown, disabled
        }

        public let apple: Rule
        public let localLaw: Rule
        /// Only property-free counts of these events are included in basic usage.
        public let countEvents: Set<String>
        /// Offer a separate, initially off switch for progress, properties and release reporting.
        public let offersDetails: Bool
        /// Change this when the purposes, recipients or disclosures change.
        public let version: String
        /// Set false to leave opt-in to Settings while retaining the automatic Turn off / Dismiss notice.
        public let promptForOptIn: Bool
        private var regionalOptIn = false
        // Only remember the publisher's extra restrictions when using live region signals.
        private(set) var regionCheck: Set<String>?

        public init(apple: Rule = .unknown, localLaw: Rule = .unknown,
                    countEvents: Set<String> = [], offersDetails: Bool = false, version: String = "1",
                    promptForOptIn: Bool = true) {
            self.apple = apple
            self.localLaw = localLaw
            self.countEvents = countEvents
            self.offersDetails = offersDetails
            self.version = version
            self.promptForOptIn = promptForOptIn
        }

        public var rule: Rule {
            if apple == .disabled || localLaw == .disabled { return .disabled }
            return !regionalOptIn && apple == .optOutAllowed && localLaw == .optOutAllowed ? .optOutAllowed : .optInRequired
        }

        /// Resolve before initialization and again when the storefront or device region changes.
        /// Only the result lives in the policy. Neither country is saved or sent to AppAbacus.
        public func regional(additionalOptInCountries: Set<String> = []) async -> Self {
            guard apple == .optOutAllowed, localLaw == .optOutAllowed else { return self }
            #if canImport(StoreKit)
            let storefront = await Storefront.current?.countryCode
            #else
            let storefront: String? = nil
            #endif
            var result = regional(storefrontCountry: storefront, deviceRegion: Self.region(of: .current),
                                  additionalOptInCountries: additionalOptInCountries)
            result.regionCheck = additionalOptInCountries
            return result
        }

        /// Use with an existing storefront observer or for deterministic testing.
        /// Both signals must be known and outside the EEA and any extra opt-in countries.
        public func regional(storefrontCountry: String?, deviceRegion: String?,
                             additionalOptInCountries: Set<String> = []) -> Self {
            var result = self
            result.regionCheck = nil
            result.regionalOptIn = true
            guard let store = Self.country(storefrontCountry), let device = Self.country(deviceRegion) else {
                return result
            }
            var restricted = Self.eea
            for code in additionalOptInCountries {
                guard let country = Self.country(code) else { return result }
                restricted.insert(country)
            }
            result.regionalOptIn = restricted.contains(store) || restricted.contains(device)
            return result
        }

        private static let eea: Set<String> = [
            "AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR", "DE", "GR", "HU", "IE", "IT",
            "LV", "LT", "LU", "MT", "NL", "PL", "PT", "RO", "SK", "SI", "ES", "SE", "IS", "LI", "NO"
        ]

        private static func region(of locale: Locale) -> String? {
            if #available(iOS 16, macOS 13, tvOS 16, watchOS 9, *) {
                return locale.region?.identifier
            } else {
                return locale.regionCode
            }
        }

        // StoreKit returns ISO alpha-3, while Locale normally supplies alpha-2.
        private static func country(_ input: String?) -> String? {
            guard let input, (2...3).contains(input.count),
                  input.allSatisfy({ $0.isASCII && $0.isLetter }),
                  let code = region(of: Locale(identifier: "und_" + input.uppercased())),
                  code.count == 2, countries.contains(code) else { return nil }
            return code
        }

        private static let countries: Set<String> = {
            let codes: [String]
            if #available(iOS 16, macOS 13, tvOS 16, watchOS 9, *) {
                codes = Locale.Region.isoRegions.map(\.identifier)
            } else {
                codes = Locale.isoRegionCodes
            }
            return Set(codes).subtracting(["EU", "EZ", "UN", "QO", "ZZ"])
        }()
    }

    public struct UsageStatus: Sendable, Equatable {
        public enum Mode: Sendable {
            case disabled, awaitingChoice, automatic, optedIn, optedOut
        }

        public let mode: Mode
        public let showNotice: Bool
        public let offersDetails: Bool
        public let includesDetails: Bool
        public var isEnabled: Bool { mode == .automatic || mode == .optedIn }
    }

    // A decision belongs to the host app, independently of keys and reporting environment.
    // Never infer permission from an existing event queue, the storefront, or an ATT result.
    struct UsageControl: Sendable {
        struct Preferences: Codable, Equatable {
            var choice: Bool?
            var details = false
            var noticeSeen = false
            var version: String
            var countEvents: Set<String>
        }

        let file: URL
        var policy: UsagePolicy
        var preferences: Preferences

        init(file: URL, policy: UsagePolicy, previousChoice: Bool?) throws {
            self.file = file
            self.policy = policy
            if FileManager.default.fileExists(atPath: file.path) {
                preferences = try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: file))
            } else {
                preferences = Preferences(choice: previousChoice, version: policy.version, countEvents: policy.countEvents)
            }
        }

        /// A refusal survives a change of purpose. Permission for an old scope does not.
        mutating func reconcile(_ next: UsagePolicy) -> Bool {
            let changed = preferences.version != next.version || preferences.countEvents != next.countEvents
            let clear = changed || (preferences.details && !next.offersDetails)
            if changed || next.rule == .disabled {
                preferences = Preferences(choice: preferences.choice == false ? false : nil,
                                          version: next.version, countEvents: next.countEvents)
            }
            policy = next
            if !next.offersDetails || !status.isEnabled { preferences.details = false }
            return clear || !status.isEnabled
        }

        var status: UsageStatus {
            let mode: UsageStatus.Mode
            if policy.rule == .disabled { mode = .disabled }
            else if let choice = preferences.choice { mode = choice ? .optedIn : .optedOut }
            else { mode = policy.rule == .optOutAllowed ? .automatic : .awaitingChoice }
            return UsageStatus(mode: mode,
                               showNotice: (mode == .awaitingChoice && policy.promptForOptIn)
                                   || (mode == .automatic && !preferences.noticeSeen),
                               offersDetails: policy.offersDetails,
                               includesDetails: (mode == .optedIn || mode == .automatic) && preferences.details && policy.offersDetails)
        }

        func save() throws {
            try JSONEncoder().encode(preferences).write(to: file, options: .atomic)
        }
    }
}
