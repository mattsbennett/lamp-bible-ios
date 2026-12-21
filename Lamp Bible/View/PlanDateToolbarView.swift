//
//  PlanDateToolbar.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2024-01-08.
//

import SwiftUI

struct PlanDateToolbarView: ToolbarContent {
    @Binding var date: Date
    @Binding var showingDatePicker: Bool
    /// Full width of the screen, from the enclosing `GeometryReader`. A principal
    /// `ToolbarItem` is laid out at its ideal size, so the stepper can only claim
    /// the bar if it is given an explicit width.
    let availableWidth: CGFloat

    /// Leave the navigation bar's margins on both sides and cap the width on iPad.
    private var stepperWidth: CGFloat {
        min(max(availableWidth - 2 * 16, 200), 520)
    }

    /// Candidate label widths, widest first. `ViewThatFits` walks these in order
    /// and takes the first that fits the pill, so the full form shows whenever
    /// there is room and only degrades under real pressure — a narrow device, a
    /// long weekday/month pairing, or large Dynamic Type.
    private enum LabelWidth {
        case full        // Sunday, August 30
        case abbreviated // Sun, Aug 30
        case minimal     // Aug 30
    }

    /// Every candidate includes the year for dates outside the current year.
    private func dateLabel(_ width: LabelWidth) -> String {
        let calendar = Calendar.current
        let isCurrentYear = calendar.component(.year, from: date)
            == calendar.component(.year, from: Date.now)

        var style: Date.FormatStyle
        switch width {
        case .full:
            style = .dateTime.weekday(.wide).day().month(.wide)
        case .abbreviated:
            style = .dateTime.weekday().day().month()
        case .minimal:
            style = .dateTime.day().month()
        }

        if !isCurrentYear {
            style = style.year()
        }

        return date.formatted(style)
    }

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            HStack(spacing: 6) {
                stepButton(days: -1, systemImage: "chevron.left")
                dateButton
                stepButton(days: 1, systemImage: "chevron.right")
            }
            .frame(width: stepperWidth)
        }
    }

    /// Each arrow has a fixed 44 pt target, leaving the rest for the date.
    private func stepButton(days: Int, systemImage: String) -> some View {
        Button {
            date = Calendar.current.date(byAdding: .day, value: days, to: date)!
        } label: {
            stepLabel(systemImage)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(days < 0 ? "Previous day" : "Next day")
    }

    @ViewBuilder
    private func stepLabel(_ systemImage: String) -> some View {
        let glyph = Image(systemName: systemImage)
            .frame(width: 44, height: 44)

        if #available(iOS 26.0, *) {
            glyph
                .glassEffect(.regular, in: Circle())
                .contentShape(Circle())
        } else {
            glyph.contentShape(Rectangle())
        }
    }

    /// One candidate label. `fixedSize` is what makes the fitting work: without it
    /// a `Text` reports that it fits at any width by truncating, so `ViewThatFits`
    /// would always settle on the first candidate.
    private func dateRow(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(Image(systemName: "calendar"))
                .font(.system(size: 17))
                .foregroundColor(Calendar.current.isDate(date, inSameDayAs: Date.now) ? .accentColor : .primary)
            Text(text)
                .font(.system(size: 16))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var dateButton: some View {
        Button {
            showingDatePicker.toggle()
        } label: {
            // Listed out rather than driven by a ForEach: ViewThatFits picks
            // between its direct subviews, and a ForEach is one subview.
            ViewThatFits(in: .horizontal) {
                dateRow(dateLabel(.full))
                dateRow(dateLabel(.abbreviated))
                dateRow(dateLabel(.minimal))
            }
            // The arrows are fixed-size circles, so all the slack in the row
            // lands here and the date pill grows to fill the bar. This also
            // gives ViewThatFits the width it measures its candidates against.
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .modifier(ConditionalGlassButtonStyle())
        .accessibilityIdentifier("lamp.plan.date")
        .sheet(
            isPresented: $showingDatePicker
        ) {
                NavigationStack {
                    DatePicker(selection: $date, displayedComponents: [.date]){
                    }
                        .datePickerStyle(.graphical)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button {
                                    date = Date.now
                                    showingDatePicker = false
                                } label: {
                                    Text("Today")
                                }
                                .tint(.accentColor)
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button {
                                    showingDatePicker = false
                                } label: {
                                    Text("Done")
                                }
                            }
                        }
                    }
                    .presentationDetents([.height(455)])
                    .presentationDragIndicator(.visible)
                    .padding()
        }
    }
}
