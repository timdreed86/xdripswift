//
//  DirectWatchAlertsView.swift
//  xDrip Watch App
//
//  Created by Paul Plant on 16/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import SwiftUI

/// Watch-local choices stay available without the phone. The phone supplies the daily
/// thresholds, while the Watch evaluates the current local time and communication window.
struct DirectWatchAlertsView: View {
    @ObservedObject var collector: DirectWatchCollector

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            List {
                if collector.splitAlarmMode || collector.alarmStatus?.notificationsAllowed == false {
                    Section {
                        if collector.alarmStatus?.notificationsAllowed == false {
                            // Without permission this Watch can never alarm: say so plainly.
                            Text(TextsDirectWatch.notificationsNotAllowed)
                                .foregroundStyle(.red)
                        }
                        if collector.splitAlarmMode && collector.alarmStatus?.isOnCharger == true {
                            // The iPhone does not wait for a Watch on its charger.
                            Text(TextsDirectWatch.watchCharging)
                                .foregroundStyle(.orange)
                        }
                        if collector.splitAlarmMode {
                            Text(String(format: TextsDirectWatch.splitModeExplanation,
                                        collector.configuration?.splitEscalationMinutes ?? 5))
                                .font(.footnote)
                        }
                    }
                }
                Section {
                    Toggle(isOn: Binding(get: { collector.urgentLowNotificationsEnabled },
                                         set: { collector.setUrgentLowNotificationsEnabled($0) })) {
                        alertLabel(TextsDirectWatch.urgentLow, schedule: collector.configuration?.urgentLowSchedule, at: timeline.date)
                    }
                    Toggle(isOn: Binding(get: { collector.lowNotificationsEnabled },
                                         set: { collector.setLowNotificationsEnabled($0) })) {
                        alertLabel(TextsDirectWatch.low, schedule: collector.configuration?.lowSchedule, at: timeline.date)
                    }
                    Toggle(isOn: Binding(get: { collector.highNotificationsEnabled },
                                         set: { collector.setHighNotificationsEnabled($0) })) {
                        alertLabel(TextsDirectWatch.high, schedule: collector.configuration?.highSchedule, above: true, at: timeline.date)
                    }
                    Toggle(isOn: Binding(get: { collector.urgentHighNotificationsEnabled },
                                         set: { collector.setUrgentHighNotificationsEnabled($0) })) {
                        alertLabel(TextsDirectWatch.urgentHigh, schedule: collector.configuration?.urgentHighSchedule, above: true, at: timeline.date)
                    }
                    Toggle(TextsDirectWatch.missedReadings, isOn: Binding(
                        get: { collector.missedReadingNotificationsEnabled },
                        set: { collector.setMissedReadingNotificationsEnabled($0) }
                    ))
                } footer: {
                    Text(TextsDirectWatch.missedReadingsExplanation + "\n\n" + TextsDirectWatch.alertExplanation)
                        .font(.footnote)
                        .foregroundStyle(.colorSecondary)
                }
            }
            .font(.system(size: 16))
            .foregroundStyle(.colorPrimary)
        }
        .navigationTitle(TextsDirectWatch.alerts)
        .onAppear { collector.refreshAlarmStatus() }
    }

    private func alertLabel(_ title: String, schedule: [DirectWatchAlertEntry]?, above: Bool = false, at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(threshold(schedule, above: above, at: date))
                .font(.footnote)
                .foregroundStyle(.colorSecondary)
        }
    }

    private func threshold(_ schedule: [DirectWatchAlertEntry]?, above: Bool, at date: Date) -> String {
        guard let entry = DirectWatchAlertEntry.current(in: schedule, at: date) else { return TextsDirectWatch.scheduleUnavailable }
        let sign = above ? ">" : "<"
        return collector.configuration?.isMgDl == false
            ? String(format: "%@ %.1f mmol/L", sign, entry.threshold / 18)
            : String(format: "%@ %.0f mg/dL", sign, entry.threshold)
    }
}
