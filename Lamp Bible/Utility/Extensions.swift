//
//  Extensions.swift
//  Lamp Bible
//
//  Created by Matthew Bennett on 2024-01-02.
//

import SwiftUI

struct ConditionalGlassButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glass)
        } else {
            content
        }
    }
}

extension View {
    // Applies the given transform if the given condition evaluates to `true`.
    // - Parameters:
    //   - condition: The condition to evaluate.
    //   - transform: The transform to apply to the source `View`.
    // - Returns: Either the original `View` or the modified `View` if the condition is `true`.
    @ViewBuilder func `if`<Content: View>(_ condition: Bool, transform: (Self) -> Content) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}

/// Swiping back held off while a screen must finish something before it's
/// left (a file page saving what was typed): counted, one per screen holding.
@MainActor
enum SwipeBack {
    static var holds = 0
}

// https://stackoverflow.com/a/71935810/3362399
// Resolves issue where NavigationLink elements inside a toolbar don't allow swipe-back navigation
extension UINavigationController: UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        return viewControllers.count > 1 && SwipeBack.holds == 0
    }

    // To make it work also with ScrollView
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

extension UIApplication {
    /// Sees work begun as the app leaves the foreground, such as an edit's
    /// save, through to its end. Without asking for the time the app can be
    /// suspended partway, and closed from the switcher before it resumes.
    @MainActor
    func finishing(_ name: String, _ work: @escaping @MainActor () async -> Void) {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = beginBackgroundTask(withName: name) { [self] in
            endBackgroundTask(taskId)
            taskId = .invalid
        }
        Task { @MainActor in
            await work()
            if taskId != .invalid {
                endBackgroundTask(taskId)
                taskId = .invalid
            }
        }
    }
}

extension Calendar {
    /// Made afresh, so it is in the time zone the device is in now.
    static var iso8601: Calendar { Calendar(identifier: .iso8601) }

    /// Where a date falls in the year plans run by: the Gregorian one,
    /// whichever calendar the device shows its dates in.
    static func planYearPosition(of date: Date) -> (day: Int, days: Int)? {
        let calendar = iso8601
        guard let day = calendar.ordinality(of: .day, in: .year, for: date),
              let days = calendar.range(of: .day, in: .year, for: date)?.count else { return nil }
        return (day, days)
    }
}

extension Int {
    // Approach with most performance, adqequate accuracy
    // https://stackoverflow.com/a/73590526/3362399
    var isALeapYear: Bool {
        if self % 4 != 0 { return false }
        if self % 400 == 0 { return true }
        if self % 100 == 0 { return false }
        return true
    }
}
