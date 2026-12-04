//
//  ProposalEditor.swift
//  SwanBar
//

import SwiftUI

/// One Encryption/Authentication row, mirroring FortiClient's "IKE Proposal" rows.
struct ProposalRow: Identifiable, Equatable {
    let id = UUID()
    var encryption: String
    var authentication: String
}

enum ProposalOptions {
    static let encryption = ["aes128", "aes192", "aes256", "3des"]
    static let authentication = ["md5", "sha1", "sha256", "sha384", "sha512"]
    static let dhGroups = [1, 2, 5, 14, 15, 16, 17, 18, 19, 20, 21]

    /// IKE DH group numbers (as FortiClient shows them) to strongSwan proposal keywords.
    static let dhKeywords: [Int: String] = [
        1: "modp768", 2: "modp1024", 5: "modp1536", 14: "modp2048", 15: "modp3072",
        16: "modp4096", 17: "modp6144", 18: "modp8192", 19: "ecp256", 20: "ecp384", 21: "ecp521"
    ]

    /// The options to offer in a picker. Legacy algorithms are only offered when the profile
    /// allows them, but a value that's already selected stays listed so the picker can show it.
    static func offered(_ options: [String], allowLegacy: Bool, keeping selected: String) -> [String] {
        guard !allowLegacy else { return options }
        return options.filter { !VPNProfile.legacyAlgorithmKeywords.contains($0) || $0 == selected }
    }

    static func isLegacy(dhGroup: Int) -> Bool {
        dhKeywords[dhGroup].map(VPNProfile.legacyAlgorithmKeywords.contains) ?? false
    }
}

extension ProposalRow {
    /// Parses strongSwan proposal strings like "aes128-sha256-modp2048" into rows + the
    /// shared DH group selection (FortiClient applies one DH group set to every row).
    static func parse(_ proposals: [String]) -> (rows: [ProposalRow], dhGroups: Set<Int>) {
        var rows: [ProposalRow] = []
        var groups = Set<Int>()
        for proposal in proposals {
            let parts = proposal.split(separator: "-").map(String.init)
            guard parts.count >= 2 else { continue }
            let encryption = parts[0]
            let authentication = parts[1]
            if parts.count >= 3,
               let group = ProposalOptions.dhKeywords.first(where: { $0.value == parts[2] })?.key {
                groups.insert(group)
            }
            if !rows.contains(where: { $0.encryption == encryption && $0.authentication == authentication }) {
                rows.append(ProposalRow(encryption: encryption, authentication: authentication))
            }
        }
        return (rows, groups)
    }

    /// Cross-products each row with each selected DH group (no groups = no modp suffix at all).
    static func build(rows: [ProposalRow], dhGroups: Set<Int>) -> [String] {
        guard !rows.isEmpty else { return [] }
        guard !dhGroups.isEmpty else {
            return rows.map { "\($0.encryption)-\($0.authentication)" }
        }
        var result: [String] = []
        for row in rows {
            for group in dhGroups.sorted() {
                guard let keyword = ProposalOptions.dhKeywords[group] else { continue }
                result.append("\(row.encryption)-\(row.authentication)-\(keyword)")
            }
        }
        return result
    }
}

/// Header with "+" and an inset list of Enc/Auth rows, laid out like a Trusted Wi-Fi list.
struct ProposalRowEditor: View {
    let title: String
    @Binding var rows: [ProposalRow]
    var allowLegacy: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    rows.append(ProposalRow(encryption: "aes256", authentication: "sha256"))
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                ForEach(Array($rows.enumerated()), id: \.element.id) { index, $row in
                    if index > 0 {
                        Divider()
                    }
                    HStack(spacing: 6) {
                        Text("Enc")
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker("Encryption", selection: $row.encryption) {
                            ForEach(ProposalOptions.offered(ProposalOptions.encryption, allowLegacy: allowLegacy, keeping: row.encryption), id: \.self) { option in
                                Text(option.uppercased()).tag(option)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()

                        Text("Auth")
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker("Authentication", selection: $row.authentication) {
                            ForEach(ProposalOptions.offered(ProposalOptions.authentication, allowLegacy: allowLegacy, keeping: row.authentication), id: \.self) { option in
                                Text(option.uppercased()).tag(option)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()

                        Spacer()

                        Button {
                            rows.removeAll { $0.id == row.id }
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .disabled(rows.count <= 1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.12))
            )
        }
        .padding(.vertical, 4)
    }
}

/// Multi-select DH group checkboxes, like FortiClient's DH Group grid.
struct DHGroupPicker: View {
    @Binding var selectedGroups: Set<Int>
    var allowLegacy: Bool = false

    private var offeredGroups: [Int] {
        ProposalOptions.dhGroups.filter { allowLegacy || !ProposalOptions.isLegacy(dhGroup: $0) || selectedGroups.contains($0) }
    }

    private let columns = [GridItem(.adaptive(minimum: 46), spacing: 8)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(offeredGroups, id: \.self) { group in
                Toggle(String(group), isOn: Binding(
                    get: { selectedGroups.contains(group) },
                    set: { isOn in
                        if isOn {
                            selectedGroups.insert(group)
                        } else {
                            selectedGroups.remove(group)
                        }
                    }
                ))
                .toggleStyle(.checkbox)
            }
        }
        .padding(.vertical, 4)
    }
}
