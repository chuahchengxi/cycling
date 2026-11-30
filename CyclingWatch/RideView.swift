//
//  RideView.swift
//  CyclingWatch
//
//  One glance: the turn arrow, how far to it, and the road. Kit's sage for the arrow,
//  Kit's gold for a hazard; black around it, as watch faces are.
//

import SwiftUI

struct RideView: View {
    let link: RideLink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let sage = Color(red: 0xA8 / 255, green: 0xB6 / 255, blue: 0x9A / 255)
    private static let gold = Color(red: 0xC5 / 255, green: 0xAF / 255, blue: 0x76 / 255)
    private static let ink = Color(red: 0x2B / 255, green: 0x2A / 255, blue: 0x27 / 255)

    var body: some View {
        Group {
            switch link.phase {
            case .waiting: message("bicycle", "Start a ride on your iPhone.\nTurns show here, with a tap on your wrist.")
            case .ended: message("flag.checkered", "Ride over.")
            case .riding, .paused: turn
            }
        }
        .overlay { if let w = link.warning { warning(w).transition(reduceMotion ? .opacity : .scale.combined(with: .opacity)) } }
        .animation(.snappy, value: link.warning?.title)
        .animation(.snappy, value: link.phase)
    }

    private var turn: some View {
        VStack(spacing: 2) {
            Text(link.phase == .paused ? "Paused" : "\(Self.distance(link.left)) left")
                .font(.footnote).foregroundStyle(.secondary)
                .contentTransition(.numericText())
            Image(systemName: link.symbol)
                .font(.system(size: 58, weight: .bold))
                .foregroundStyle(Self.sage)
                .contentTransition(.symbolEffect(.replace))
                .frame(height: 70)
            Text(Self.distance(link.toTurn))
                .font(.system(.title, design: .rounded).weight(.bold).monospacedDigit())
                .contentTransition(.numericText())
            Text(link.road.isEmpty ? link.instruction : link.road)
                .font(.footnote).lineLimit(2).multilineTextAlignment(.center)
        }
        .animation(.snappy, value: link.symbol)
        .animation(.snappy, value: link.toTurn)
        .opacity(link.phase == .paused ? 0.5 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In \(Self.distance(link.toTurn)), \(link.instruction)")
    }

    private func message(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 40, weight: .semibold)).foregroundStyle(Self.sage)
            Text(text).font(.footnote).multilineTextAlignment(.center)
        }
    }

    private func warning(_ w: (title: String, detail: String)) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 34, weight: .bold))
            Text(w.title).font(.headline).multilineTextAlignment(.center)
            Text(w.detail).font(.footnote).multilineTextAlignment(.center).lineLimit(3)
        }
        .foregroundStyle(Self.ink)   // ink on Kit gold: 7:1
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Self.gold)
        .accessibilityElement(children: .combine)
    }

    /// "80 m", "1.2 km".
    static func distance(_ m: Int) -> String {
        m < 1000 ? "\(m) m" : String(format: "%.1f km", Double(m) / 1000)
    }
}
