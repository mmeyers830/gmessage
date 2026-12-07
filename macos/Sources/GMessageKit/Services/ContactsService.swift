import AppKit
import Contacts
import Foundation
import Observation

public struct MacContactRecord: Sendable {
    public let fullName: String
    public let phoneNumber: String
    public let thumbnailData: Data?
}

@MainActor
@Observable
public final class ContactsService {
    public static let shared = ContactsService()

    private struct IndexedMacContact: Sendable {
        let contact: Contact
        let nickname: String
    }

    @ObservationIgnored private let store = CNContactStore()
    @ObservationIgnored private var byDigits: [String: MacContactRecord] = [:]
    public private(set) var contactsVersion: Int = 0
    private var allContacts: [IndexedMacContact] = []
    @ObservationIgnored private var imageCache: [String: NSImage] = [:]
    public private(set) var authorizationStatus: CNAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)

    private init() {}

    public func refreshAuthorizationStatus() {
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    }

    public func loadIfAuthorized() {
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        if authorizationStatus == .authorized {
            refreshContacts()
        }
    }

    public func requestAccessAndLoad() async -> Bool {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        authorizationStatus = status
        if status == .authorized {
            refreshContacts()
            return true
        }
        do {
            let granted = try await store.requestAccess(for: .contacts)
            authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
            if granted {
                refreshContacts()
            }
            return granted
        } catch {
            authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
            return false
        }
    }

    public func refreshContacts() {
        let contactStore = self.store
        Task.detached(priority: .utility) {
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactNicknameKey as CNKeyDescriptor,
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
                CNContactThumbnailImageDataKey as CNKeyDescriptor
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            var map: [String: MacContactRecord] = [:]
            var list: [IndexedMacContact] = []

            try? contactStore.enumerateContacts(with: request) { cn, _ in
                let fullName = [cn.givenName, cn.familyName]
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespaces)
                let nickname = cn.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedName: String
                if !fullName.isEmpty {
                    resolvedName = fullName
                } else if !nickname.isEmpty {
                    resolvedName = nickname
                } else {
                    resolvedName = cn.organizationName
                }
                guard !resolvedName.isEmpty else { return }

                for phone in cn.phoneNumbers {
                    let raw = phone.value.stringValue
                    let digits = PhoneNormalizer.digitsOnly(raw)
                    guard digits.count >= 5 else { continue }
                    let rec = MacContactRecord(
                        fullName: resolvedName,
                        phoneNumber: raw,
                        thumbnailData: cn.thumbnailImageData
                    )
                    map[digits] = rec
                    list.append(IndexedMacContact(
                        contact: Contact(
                            participantId: nil,
                            contactId: cn.identifier,
                            name: resolvedName,
                            phoneNumber: raw,
                            formattedNumber: raw,
                            avatarHexColor: nil,
                            fromMacContacts: true
                        ),
                        nickname: nickname
                    ))
                }
            }

            let finalMap = map
            let finalList = list.sorted { $0.contact.name.localizedCaseInsensitiveCompare($1.contact.name) == .orderedAscending }
            await MainActor.run {
                self.byDigits = finalMap
                self.allContacts = finalList
                self.imageCache.removeAll()
                self.contactsVersion &+= 1
            }
        }
    }

    public func hasContact(forPhone phone: String?) -> Bool {
        _ = contactsVersion
        guard let phone, !phone.isEmpty else { return false }
        let digits = PhoneNormalizer.digitsOnly(phone)
        return !digits.isEmpty && byDigits[digits] != nil
    }

    public func resolvedName(forPhone phone: String?, fallback: String) -> String {
        _ = contactsVersion
        guard let phone, !phone.isEmpty else { return fallback }
        let digits = PhoneNormalizer.digitsOnly(phone)
        if let rec = byDigits[digits], !rec.fullName.isEmpty {
            return rec.fullName
        }
        return fallback
    }

    public func avatarImage(forPhone phone: String?) -> NSImage? {
        _ = contactsVersion
        guard let phone, !phone.isEmpty else { return nil }
        let digits = PhoneNormalizer.digitsOnly(phone)
        if let cached = imageCache[digits] {
            return cached
        }
        guard let data = byDigits[digits]?.thumbnailData,
              let img = NSImage(data: data) else {
            return nil
        }
        imageCache[digits] = img
        return img
    }

    public func macContacts(matching query: String) -> [Contact] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return allContacts.prefix(50).map(\.contact) }
        let digits = PhoneNormalizer.digitsOnly(q)
        return allContacts.filter { entry in
            entry.contact.name.lowercased().contains(q)
                || (!entry.nickname.isEmpty && entry.nickname.lowercased().contains(q))
                || entry.contact.phoneNumber.lowercased().contains(q)
                || (!digits.isEmpty && PhoneNormalizer.digitsOnly(entry.contact.phoneNumber).contains(digits))
        }.prefix(50).map(\.contact)
    }
}
