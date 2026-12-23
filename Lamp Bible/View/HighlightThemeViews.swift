//
//  HighlightThemeViews.swift
//  Lamp Bible
//
//  Created by Claude on 2025-04-12.
//

import SwiftUI

// MARK: - Theme Editor Sheet

/// Sheet for editing a single highlight theme (color+style combo)
struct HighlightThemeEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let setId: String
    let color: HighlightColor
    let style: HighlightStyle
    let existingTheme: HighlightTheme?
    /// The theme, and what this device had ended as the sheet opened.
    let onSave: (HighlightTheme, Int) -> Void
    @State private var since = HighlightManager.shared.since

    @State private var name: String = ""
    @State private var themeDescription: String = ""

    init(setId: String, color: HighlightColor, style: HighlightStyle, existingTheme: HighlightTheme? = nil,
         onSave: @escaping (HighlightTheme, Int) -> Void) {
        self.setId = setId
        self.color = color
        self.style = style
        self.existingTheme = existingTheme
        self.onSave = onSave
        _name = State(initialValue: existingTheme?.name ?? "")
        _themeDescription = State(initialValue: existingTheme?.themeDescription ?? "")
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    // Preview of the color+style
                    HStack {
                        ThemePreviewSwatch(color: color, style: style)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(style.displayName)
                                .font(.headline)
                            Text(color.hex)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                Section(header: Text("Theme")) {
                    TextField("Name (e.g., Promises, Commands)", text: $name)

                    TextField("Description (optional)", text: $themeDescription, axis: .vertical)
                        .lineLimit(2...4)
                }

                if existingTheme != nil {
                    Section {
                        Button(role: .destructive) {
                            deleteTheme()
                        } label: {
                            HStack {
                                Spacer()
                                Text("Remove Theme")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(existingTheme != nil ? "Edit Theme" : "Add Theme")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveTheme()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in dismiss() }
        .staysForLinks(whileUnsaved: name != (existingTheme?.name ?? "")
            || themeDescription != (existingTheme?.themeDescription ?? ""))
    }

    private func saveTheme() {
        let theme = HighlightTheme(
            setId: setId,
            color: color,
            style: style,
            name: name.trimmingCharacters(in: .whitespaces),
            description: themeDescription.trimmingCharacters(in: .whitespaces).isEmpty ? nil : themeDescription.trimmingCharacters(in: .whitespaces)
        )
        onSave(theme, since)
        dismiss()
    }

    private func deleteTheme() {
        if let existing = existingTheme {
            HighlightManager.shared.changeTheme(existing, removing: true, since: since)
        }
        dismiss()
    }
}

// MARK: - Theme Preview Swatch

/// Preview of a color+style combination
struct ThemePreviewSwatch: View {
    let color: HighlightColor
    let style: HighlightStyle

    var body: some View {
        ZStack {
            // Background showing the style
            RoundedRectangle(cornerRadius: 6)
                .fill(style == .highlight ? color.color.opacity(0.4) : Color.clear)
                .frame(width: 44, height: 28)

            // Text sample
            Text("Aa")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(.primary)

            // Underline for underline styles
            if style != .highlight {
                style.underlineShape(color: color.color)
                    .frame(width: 28, height: 4)
                    .offset(y: 10)
            }
        }
        .frame(width: 44, height: 32)
    }
}

// MARK: - Highlight Style Extension

extension HighlightStyle {
    @ViewBuilder
    func underlineShape(color: Color) -> some View {
        switch self {
        case .highlight:
            EmptyView()
        case .underlineSolid:
            Rectangle()
                .fill(color)
        case .underlineDashed:
            Rectangle()
                .fill(color)
                .mask(
                    HStack(spacing: 2) {
                        ForEach(0..<5, id: \.self) { _ in
                            Rectangle()
                                .frame(width: 4)
                        }
                    }
                )
        case .underlineDotted:
            Rectangle()
                .fill(color)
                .mask(
                    HStack(spacing: 3) {
                        ForEach(0..<7, id: \.self) { _ in
                            Circle()
                                .frame(width: 3, height: 3)
                        }
                    }
                )
        }
    }
}
